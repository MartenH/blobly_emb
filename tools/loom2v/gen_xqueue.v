module main

import tools.ecumodel

// Queued signals between two cores' images (docs/xcore.md "Event queues"): where the two pieces of
// each queue are, and the calls either image makes on them. The queue is boards/common/xevq.h
// through xcore_owner.c and xcore_sat.c: a ring in the sending core's shared window and its reader's
// end, four words, in the reading core's, so each window keeps its one writing core. What the
// handlers, the ports and the scheduler see of it is what gen_queue.v gives them for every queue.

// XQueue is one queue between the cores: a queued signal's events, or the frames of a bus one core
// drives and the other needs (gen_satcomm.v)
struct XQueue {
	name  string
	up    bool   // from the satellite to the owner
	sat   string // the satellite's partition
	depth int    // the items it holds
	size  int    // the bytes of one
	items string // an item's fields in order, for the layout id
	raw   bool   // frames, not a signal's events
	bus   string // ... of this bus
	ring  int    // its byte offset in the sender's window
	end   int    // the end's in the reader's
}

const xqueue_end_bytes = 16 // XEVQ_END_WORDS u32s

// queue_crosses: a queued signal whose sender and reader are on two images. A bus is the owner's, but
// one a satellite's core drives (bus_part): its frames cross whole and are decoded where they are read,
// so an event received on it is queued on the reader's own core.
fn queue_crosses(si SigInfo, p PartMap) bool {
	if si.rx && si.bus in p.bus_part {
		return false
	}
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
	part := ep_part(p, if si.rx && si.bus in p.bus_part { si.to } else { si.from })
	return if p.external[part] or { false } { part } else { '' }
}

// xqueue_derive lays the queues between the cores behind the windows' other channels: the rings,
// each from a 32-byte line, then the ends. The queued signals' come first, then the frames' of a bus
// a satellite's core drives.
fn xqueue_derive(mut m Model) {
	ups := xqueue_ups(m.sig_names, m.sig_of, m.part)
	mut all := []XQueue{}
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if !queue_crosses(si, m.part) {
			continue
		}
		up := name in ups
		all << XQueue{
			name:  name
			up:    up
			sat:   ep_part(m.part, if up { si.from } else { si.to })
			depth: si.queue
			size:  ecumodel.signal_struct_size(si.fields.map(it.typ))
			items: si.fields.map('${it.name}=${it.typ},').join('')
		}
	}
	all << raw_queues(m)
	mut ring := []int{}
	for q in all {
		bytes := 4 * ring_words(q.depth, q.size)
		if q.up {
			ring << m.xcore_xw_total
			m.xcore_xw_total += bytes
		} else {
			ring << m.xdown_total
			m.xdown_total += bytes
		}
	}
	for i, q in all {
		m.xqueues << XQueue{
			...q
			ring: ring[i]
			end:  if q.up { m.xdown_total } else { m.xcore_xw_total }
		}
		if q.up {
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

// sent_by: `part`'s image ('' the owner) puts the items in
fn (q XQueue) sent_by(part string) bool {
	return if part == '' { !q.up } else { q.up && q.sat == part }
}

// taken_by: `part`'s image takes them out
fn (q XQueue) taken_by(part string) bool {
	return if part == '' { q.up } else { !q.up && q.sat == part }
}

fn (q XQueue) ring_name() string {
	return 'xq_ring_${snake(q.name)}'
}

fn (q XQueue) end_name() string {
	return 'xq_end_${snake(q.name)}'
}

// consts: the queue's two places, by which both images' code names it. Words 1 and 2 of the ring are
// its loss count and its peak, as every queue's are.
fn (q XQueue) consts() []string {
	from, to := if q.up { 'satellite', 'owner' } else { 'owner', 'satellite' }
	return [
		'',
		'// events of "${q.name}", ${from} -> ${to}: ${q.depth} waiting at most; the ring is at this byte of the',
		"// ${from}'s shared window, how far they are taken at the second of the ${to}'s (xevq.h)",
		'const ${q.ring_name()} = u32(${q.ring})',
		'const ${q.end_name()} = u32(${q.end})',
	]
}

// xqueue_decls: the calls `part`'s image makes ('' the owner)
fn xqueue_decls(m Model, part string) []string {
	sends := m.xqueues.filter(it.sent_by(part))
	takes := m.xqueues.filter(it.taken_by(part))
	mut g := []string{}
	if sends.len > 0 {
		f := sends[0].fns()
		g << 'fn ${f}_init(u32) // an empty queue to the other core (its ring), once per boot'
		g << 'fn ${f}_push(u32, u32, u32, u32, voidptr) int // (ring, end, depth, item size, &item); 0 = full, counted lost'
		g << 'fn ${f}_drop(u32, u32) // (ring, n) events the sender had no room to hand over'
		if part == '' && sends.any(it.raw) {
			g << 'fn ${f}_room(u32, u32, u32) int // (ring, end, depth): an item sent now is passed on at once'
		}
	}
	if takes.len > 0 {
		f := takes[0].fns()
		g << 'fn ${f}_pending(u32, u32, u32) int // (ring, end, depth): an event of the other core waits'
		g << 'fn ${f}_pop(u32, u32, u32, u32, voidptr, &u32) int // (ring, end, depth, item size, &item, &lost before it); 0 = none'
		if part != '' && takes.any(it.raw) {
			g << 'fn ${f}_taking(u32, u32, int) // (ring, end, on): whether what is sent from here on is passed on at once'
		}
	}
	return g
}

// xqueue_init_lines: the sending image's boot, behind its window's gate
fn xqueue_init_lines(m Model, part string) []string {
	mut g := []string{}
	for q in m.xqueues {
		if q.sent_by(part) {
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
		desc += 'q:${q.name}:${if q.up { 'up' } else { 'down' }}:${q.ring}:${q.end}:${q.depth}x${q.size}[${q.items}]|'
	}
	return desc
}
