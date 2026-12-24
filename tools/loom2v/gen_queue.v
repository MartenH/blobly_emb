module main

import tools.ecumodel

// Queued signals (docs/communication.md "Queued signals"): the emission. What a queued signal and a
// received handler may be is ecumodel's (queue.v there), refused before this runs.
//
// A queue is one zeroed u32 array in bss and the ring in boards/common/evq.h, the same on the host
// and on every board, whether its two ends share a thread or not. The sender's Out port holds the
// events it sent this run and the glue queues them when the handler returns, as it publishes every
// other output; the reader's handler is registered on_event and its glue takes one event per run.

// queued: `name` is an event signal
fn queued(m Model, name string) bool {
	return (m.sig_of[name] or { SigInfo{} }).queue > 0
}

fn queue_global(name string) string {
	return 'g_evq_${snake(name)}'
}

// queue_words: the ring's size, EVQ_WORDS of boards/common/evq.h
fn queue_words(si SigInfo) int {
	return 4 + si.queue * (1 + (sig_struct_size(si) + 3) / 4)
}

// queue_globals: every queue's storage. By name, so a debugger reads its loss count and its peak
// (words 1 and 2) — how deep a queue has to be is a number a run gives.
fn queue_globals(m Model) []string {
	mut out := []string{}
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if si.queue == 0 {
			continue
		}
		out << ''
		out << '// events of "${name}": ${si.queue} waiting at most (boards/common/evq.h: head, lost, peak, tail, slots)'
		out << exported_global(queue_global(name), '[${queue_words(si)}]u32')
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
	return 'evq.push(&${queue_global(si.name)}[0], ${si.queue}, u32(sizeof(sig.${si.name})), ${ptr})'
}

// queue_take_lines: the event this run is for
fn queue_take_lines(m Model, name string) []string {
	si := m.sig_of[name] or { return []string{} }
	f := snake(name)
	return [
		'\tif !evq.pop(&${queue_global(name)}[0], ${si.queue}, u32(sizeof(sig.${name})), &inp.${f}, &st.evq_seen_${f}, &inp.${f}_lost) {',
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
		'\t\tevq.drop(&${queue_global(name)}[0], outp.${f}.refused)',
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
		'\treturn evq.pending(&${queue_global(signal)}[0])',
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
