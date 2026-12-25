module main

import tools.ecumodel

// Queued signals between two cores' images (docs/xcore.md "Event queues"): where the two pieces of
// each queue are, and the calls either image makes on them. The queue is boards/common/xevq.h
// through xcore_owner.c and xcore_sat.c: a ring in the sending core's shared window and its reader's
// end, four words, in the reading core's, so each window keeps its one writing core. What the
// handlers, the ports and the scheduler see of it is what gen_queue.v gives them for every queue.

// XQueue is one queue between the cores
struct XQueue {
	name string
	up   bool // from the satellite to the owner
	ring int  // its byte offset in the sender's window
	end  int  // the end's in the reader's
}

const xqueue_end_bytes = 16 // XEVQ_END_WORDS u32s

// queue_crosses: a queued signal whose sender and reader are on two images. A bus is the owner's.
fn queue_crosses(si SigInfo, p PartMap) bool {
	from := p.external[ep_part(p, si.from)] or { false }
	to := p.external[ep_part(p, si.to)] or { false }
	return si.queue > 0 && from != to
}

// xqueue_ups: the queued signals a satellite sends to the owner
fn xqueue_ups(sig_names []string, sig_of map[string]SigInfo, p PartMap) []string {
	return sig_names.filter(fn [sig_of, p] (n string) bool {
		si := sig_of[n] or { return false }
		return queue_crosses(si, p) && (p.external[ep_part(p, si.from)] or { false })
	})
}

// queue_image: the image a queue on one core belongs to: a satellite's partition, '' for the owner
fn queue_image(si SigInfo, p PartMap) string {
	part := ep_part(p, si.from)
	return if p.external[part] or { false } { part } else { '' }
}

// xqueue_derive lays the queues between the cores behind the windows' other channels: the rings,
// each from a 32-byte line, then the ends.
fn xqueue_derive(mut m Model) {
	names := m.sig_names.filter(queue_crosses(m.sig_of[it] or { SigInfo{} }, m.part))
	ups := xqueue_ups(m.sig_names, m.sig_of, m.part)
	mut ring := map[string]int{}
	for name in names {
		bytes := 4 * queue_words(m.sig_of[name] or { SigInfo{} })
		if name in ups {
			ring[name] = m.xcore_xw_total
			m.xcore_xw_total += bytes
		} else {
			ring[name] = m.xdown_total
			m.xdown_total += bytes
		}
	}
	for name in names {
		up := name in ups
		m.xqueues << XQueue{
			name: name
			up:   up
			ring: ring[name]
			end:  if up { m.xdown_total } else { m.xcore_xw_total }
		}
		if up {
			m.xdown_total += xqueue_end_bytes
		} else {
			m.xcore_xw_total += xqueue_end_bytes
		}
	}
}

fn xqueue_of(m Model, name string) ?XQueue {
	for q in m.xqueues {
		if q.name == name {
			return q
		}
	}
	return none
}

// fns: the prefix of the seam's functions for this queue, in both images
fn (q XQueue) fns() string {
	return if q.up { 'C.xcore_uq' } else { 'C.xcore_oq' }
}

fn (q XQueue) ring_name() string {
	return 'xq_ring_${snake(q.name)}'
}

fn (q XQueue) end_name() string {
	return 'xq_end_${snake(q.name)}'
}

// consts: the queue's two places, by which both images' code names it. Words 1 and 2 of the ring are
// its loss count and its peak, as every queue's are.
fn (q XQueue) consts(depth int) []string {
	from, to := if q.up { 'satellite', 'owner' } else { 'owner', 'satellite' }
	return [
		'',
		'// events of "${q.name}", ${from} -> ${to}: ${depth} waiting at most; the ring is at this byte of the',
		"// ${from}'s shared window, how far they are taken at the second of the ${to}'s (xevq.h)",
		'const ${q.ring_name()} = u32(${q.ring})',
		'const ${q.end_name()} = u32(${q.end})',
	]
}

// xqueue_decls: the calls `part`'s image makes ('' the owner)
fn xqueue_decls(m Model, part string) []string {
	mut sends := []XQueue{}
	mut takes := []XQueue{}
	for q in m.xqueues {
		si := m.sig_of[q.name] or { continue }
		from, to := ep_part(m.part, si.from), ep_part(m.part, si.to)
		if (part == '' && !q.up) || (part != '' && from == part) {
			sends << q
		}
		if (part == '' && q.up) || (part != '' && to == part) {
			takes << q
		}
	}
	mut g := []string{}
	if sends.len > 0 {
		f := sends[0].fns()
		g << 'fn ${f}_init(u32) // an empty queue to the other core (its ring), once per boot'
		g << 'fn ${f}_push(u32, u32, u32, u32, voidptr) int // (ring, end, depth, item size, &item); 0 = full, counted lost'
		g << 'fn ${f}_drop(u32, u32) // (ring, n) events the sender had no room to hand over'
	}
	if takes.len > 0 {
		f := takes[0].fns()
		g << 'fn ${f}_pending(u32, u32) int // (ring, end): an event of the other core waits'
		g << 'fn ${f}_pop(u32, u32, u32, u32, voidptr, &u32) int // (ring, end, depth, item size, &item, &lost before it); 0 = none'
	}
	return g
}

// xqueue_init_lines: the sending image's boot, behind its window's gate
fn xqueue_init_lines(m Model, part string) []string {
	mut g := []string{}
	for q in m.xqueues {
		from := ep_part(m.part, (m.sig_of[q.name] or { SigInfo{} }).from)
		if (part == '' && !q.up) || (part != '' && from == part) {
			g << '\t${q.fns()}_init(${q.ring_name()}) // ${q.name}, events'
		}
	}
	return g
}

// xqueue_gen_h: the queues' part of gen/xcore_gen.h
fn xqueue_gen_h(m Model) []string {
	if m.xqueues.len == 0 {
		return []string{}
	}
	mut g := [
		"/* event queues (xevq.h): each ring at a byte offset of its sender's window, its end of the",
		" * reader's. OQ = owner -> satellite, UQ = satellite -> owner. */",
	]
	for q in m.xqueues {
		n := '${if q.up { 'UQ' } else { 'OQ' }}_${snake(q.name).to_upper()}'
		g << '#define XCORE_${n}_RING ${q.ring}u'
		g << '#define XCORE_${n}_END ${q.end}u'
	}
	return g
}

// xqueue_layout_desc: the queues' part of the layout-id string: both offsets, the depth, the item's
// size and its fields in order, since the item is the signal's struct as it is
fn xqueue_layout_desc(m Model) string {
	mut desc := ''
	for q in m.xqueues {
		si := m.sig_of[q.name] or { continue }
		fs := si.fields.map('${it.name}=${it.typ},').join('')
		size := ecumodel.signal_struct_size(si.fields.map(it.typ))
		desc += 'q:${q.name}:${if q.up { 'up' } else { 'down' }}:${q.ring}:${q.end}:${si.queue}x${size}[${fs}]|'
	}
	return desc
}
