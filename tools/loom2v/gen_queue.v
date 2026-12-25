module main

import tools.ecumodel

// Queued signals (docs/communication.md "Queued signals"): the emission. What a queued signal and a
// received handler may be is ecumodel's (queue.v there), refused before this runs.
//
// A queue is the ring in boards/common/evq.h, the same on the host and on every board, whether its
// two ends share a thread or not. Its storage is the platform's, as a latest-value cell's is: one
// arena behind comm/evq, in which this file gives each queue its place. The generated code of both
// partitions holds that offset and no memory. The sender's Out port holds the
// events it sent this run and the glue queues them when the handler returns, as it publishes every
// other output; the reader's handler is registered on_event and its glue takes one event per run.

// queued: `name` is an event signal
fn queued(m Model, name string) bool {
	return (m.sig_of[name] or { SigInfo{} }).queue > 0
}

// queue_off_name: the generated constant that is a queue's place in the arena
fn queue_off_name(name string) string {
	return 'evq_off_${snake(name)}'
}

// the arena's size where the node's queues do not set it: osal_native.c's EVQ_ARENA_WORDS, and the
// default of comm/evq's store_d_freestanding.v, which a bare-metal Makefile gets (both pinned equal
// by queue_gen_test.v). A ThreadX image's is exactly what its queues need (queue_build_flag).
const evq_host_words = 65536
const evq_bare_words = 1024

// queue_words: what a queue takes of the arena — EVQ_WORDS of boards/common/evq.h, rounded up to 16
// words so that no two queues share a cache line
fn queue_words(si SigInfo) int {
	ring := 4 + si.queue * (1 + (ecumodel.signal_struct_size(si.fields.map(it.typ)) + 3) / 4)
	return (ring + 15) / 16 * 16
}

// queue_offsets: where each queue starts in the arena, and how many words they take together
fn queue_offsets(m Model) (map[string]int, int) {
	mut off := map[string]int{}
	mut next := 0
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if si.queue > 0 {
			off[name] = next
			next += queue_words(si)
		}
	}
	return off, next
}

// validate_queue_arena: the node's queues fit the storage its platform has for them
fn validate_queue_arena(m Model) {
	_, words := queue_offsets(m)
	room := if m.target.threadx {
		return
	} else if m.target.on {
		evq_bare_words
	} else {
		evq_host_words
	}
	if words > room {
		panic('loom2v: the queued signals need ${words * 4} bytes together, and this target holds ${room * 4} — shorten a `queue` or make an event smaller')
	}
}

// queue_build_flag: the arena's size for gen/loom_build.mk's LOOM_VDEFS
fn queue_build_flag(m Model) string {
	_, words := queue_offsets(m)
	return if words > 0 { ' -d evq_words=${words}' } else { '' }
}

// queue_consts: every queue's place in the arena, what its two partitions name it by. A bench reads
// a queue's loss count and peak there (words 1 and 2 from it) — how deep a queue has to be is a
// number a run gives.
fn queue_consts(m Model) []string {
	off, _ := queue_offsets(m)
	mut out := []string{}
	for name, at in off {
		si := m.sig_of[name] or { continue }
		out << ''
		out << '// events of "${name}": ${si.queue} waiting at most, at this word of the platform\'s arena (comm/evq)'
		out << 'const ${queue_off_name(name)} = u32(${at})'
	}
	return out
}

// queue_state_fields: what an FB's thread keeps for the events its handlers take
fn queue_state_fields(m Model, fb string) []string {
	return (m.fb_reads_by[fb] or { []string{} }).filter(queued(m, it)).map('\tevq_seen_${snake(it)} u32 // the losses it has reported')
}

// queue_out_types: the port types sent events are held in, one per queued signal an FB sends —
// not per handler, since two on one thread may send the same one
fn queue_out_types(m Model) []string {
	mut out := []string{}
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if si.queue == 0 || si.rx {
			continue
		}
		t := ecumodel.queue_out_type(name)
		out << ''
		out << '// ${t}: the "${name}" events one run of a handler sends, oldest first'
		out << 'pub struct ${t} {'
		out << 'pub mut:'
		out << '\titems   [${si.queue}]sig.${name}'
		out << '\tlen     u32 // how many of them are sent'
		out << '\trefused u32 // sent past the ${si.queue} the queue holds: counted as lost'
		out << '}'
		out << ''
		out << '// send adds an event; false when this run has already sent as many as the queue holds'
		out << 'pub fn (mut q ${t}) send(e sig.${name}) bool {'
		out << '\tif q.len >= ${si.queue} {'
		out << '\t\tq.refused++'
		out << '\t\treturn false'
		out << '\t}'
		out << '\tq.items[q.len] = e'
		out << '\tq.len++'
		out << '\treturn true'
		out << '}'
	}
	return out
}

fn queue_port_write(name string) string {
	return '\t${snake(name)} ${ecumodel.queue_out_type(name)} // send() each event'
}

// queue_port_read: beside the event, the count of those dropped before it, and for a service, which
// also runs without one, whether there is one
fn queue_port_read(m Model, fb string, name string) []string {
	if !queued(m, name) {
		return []string{}
	}
	mut out := ['\t${snake(name)}_lost u32 // events dropped just before this one (the queue was full)']
	if is_service(m, fb) {
		out << '\t${snake(name)}_new bool // this run has an event of it; false: woken by something else, or by its timeout'
	}
	return out
}

// queue_push_line: one event into its queue, from a pointer to it
fn queue_push_line(si SigInfo, ptr string) string {
	return 'evq.push(${queue_off_name(si.name)}, ${si.queue}, u32(sizeof(sig.${si.name})), ${ptr})'
}

// queue_take_lines: the event this run is for
fn queue_take_lines(m Model, name string) []string {
	si := m.sig_of[name] or { return []string{} }
	f := snake(name)
	return [
		'\tif !evq.pop(${queue_off_name(name)}, ${si.queue}, u32(sizeof(sig.${name})), &inp.${f}, &st.evq_seen_${f}, &inp.${f}_lost) {',
		'\t\treturn // no event: nothing to run on',
		'\t}',
	]
}

// queue_send_lines: the events a run sent, queued in order
fn queue_send_lines(m Model, name string) []string {
	si := m.sig_of[name] or { return []string{} }
	f := snake(name)
	mut out := [
		'\tfor i in 0 .. outp.${f}.len {',
		'\t\t${queue_push_line(si, '&outp.${f}.items[i]')}',
		'\t}',
		'\tif outp.${f}.refused > 0 {',
		'\t\tevq.drop(${queue_off_name(name)}, outp.${f}.refused)',
		'\t}',
	]
	wake := service_wake_line(m, name)
	if wake != '' {
		out << ['\tif outp.${f}.len > 0 {', '\t\t${wake}', '\t}']
	}
	return out
}

fn queue_pending_name(signal string) string {
	return 'evq_pending_${snake(signal)}'
}

// queue_pending_fn: the scheduler's question for the handler `signal` runs
fn queue_pending_fn(signal string) []string {
	return [
		'',
		'fn ${queue_pending_name(signal)}(_ voidptr) bool {',
		'\treturn evq.pending(${queue_off_name(signal)})',
		'}',
	]
}

// validate_queue_frames: a queued signal's frame is one the receive rule does not judge. A deadline
// or a failed check is a STATUS, published in place of a value; an event has no place for one, and
// a frame dropped by its check would be an event missing with nothing said.
fn validate_queue_frames(m Model) {
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if si.queue > 0 && si.rx && rx_monitored(m, si.dbc_msg, si.bus) {
			panic('loom2v: queued signal "${name}" is received in frame "${si.dbc_msg}", which has a deadline, E2E or SecOC — their verdict is a receive status, and an event carries none')
		}
	}
}

// queue_import: the generated module's import of the ring, when a queue is configured
fn queue_import(m Model) []string {
	if m.sig_names.any(queued(m, it)) {
		return ['import comm.evq // the event queues, over boards/common/evq.h']
	}
	return []string{}
}
