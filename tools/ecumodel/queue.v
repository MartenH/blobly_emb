module ecumodel

import toml
import tools.cfgschema

// Queued signals and the received trigger (docs/communication.md "Queued signals") — the ONE
// statement of what they may be, which ecucheck refuses a node by and loom2v generates from.
//
// `queue = N` on a [[signal]] makes it an EVENT: every one an FB sends (or a frame brings) reaches
// its reader, in order, instead of the latest replacing the rest. Its reader is a handler with
// `on = "<Signal>"` in place of `period_ms`: it runs once per event, with that event in its ports.
// The two go together — a periodic handler would see an event late, or two at once, and a latest
// value has no arrivals to run on — so each is refused without the other.

pub const queue_staged_max = 256 // bytes of events one handler's Out port may hold: its thread's RAM, cleared every run

// queue_depth: how many events a [[signal]] holds, 0 for one that carries its latest value
pub fn queue_depth(sm map[string]toml.Any) int {
	return int((sm['queue'] or { toml.Any(0) }).int())
}

// handler_on: the queued signal whose events run a handler, '' for a periodic one
pub fn handler_on(hm map[string]toml.Any) string {
	return str_of(hm, 'on')
}

// handler_ports: the name a handler's port structs are built on (`<it>In`, `<it>Out`). A received
// handler's carries its signal, so it stands beside the FB's periodic handler and its other events.
pub fn handler_ports(fb string, hm map[string]toml.Any) string {
	return fb + pascal_of(handler_on(hm))
}

// queue_out_type: the port type a sender's Out holds a queued signal in
pub fn queue_out_type(signal string) string {
	return pascal_of(signal) + 'Events'
}

// pascal_of: a DBC may spell a bus signal in any case; a type name starts with a capital
fn pascal_of(s string) string {
	return if s == '' { s } else { s[..1].to_upper() + s[1..] }
}

// QueueHandler is a handler as these rules see it
struct QueueHandler {
	fb      string
	at      string // "Fb.handler"
	thread  string
	part    string
	on      string
	ports   string
	service bool // it takes events without `on`: each waiting one at its next wake
	reads   []string
	writes  []string
}

fn queue_handlers(doc toml.Doc) []QueueHandler {
	thread_part := thread_partitions(doc)
	mut out := []QueueHandler{}
	for c in app_units(doc) {
		cm := c.as_map()
		fb := str_of(cm, 'name')
		thr := str_of(cm, 'thread')
		for h in arr_of(cm, 'handler') {
			hm := h.as_map()
			out << QueueHandler{
				fb:      fb
				at:      '${fb}.${str_of(hm, 'name')}'
				thread:  thr
				part:    thread_part[thr] or { '' }
				on:      handler_on(hm)
				ports:   handler_ports(fb, hm)
				service: is_service(cm)
				reads:   arr_of(hm, 'reads').map(it.string())
				writes:  arr_of(hm, 'writes').map(it.string())
			}
		}
	}
	return out
}

// validate_queues: every rule a document alone can settle. What needs the DBC (a frame the receive
// rule checks) is loom2v's validate_queue_frames.
fn validate_queues(doc toml.Doc, ends map[string]SigEnds, bus_names map[string]bool) []string {
	mut errs := []string{}
	handlers := queue_handlers(doc)
	own_image := image_partitions_of(doc)
	mut generated := map[string]bool{}
	for p in toml_arr(doc, 'partition') {
		pm := p.as_map()
		generated[str_of(pm, 'name')] = str_of(pm, 'image') != ''
	}
	thread_part := thread_partitions(doc)
	mut queued := map[string]bool{}
	mut declared := map[string]bool{}
	mut staged := map[string]string{} // FB-sent queued signal -> its events in an Out port, "16 x 8"
	mut staged_bytes := map[string]int{}
	key := cfgschema.ecu.key('signal', 'queue')

	for sg in toml_arr(doc, 'signal') {
		sm := sg.as_map()
		name := str_of(sm, 'name')
		declared[name] = true
		if 'queue' !in sm {
			continue
		}
		queued[name] = true
		at := 'queued signal "${name}"'
		raw := sm['queue'] or { toml.Any(0) }
		if raw !is i64 || !key.in_range(raw.i64()) {
			errs << 'signal "${name}" queue must be an integer ${key.min}..${key.max} — how many events wait for its handler'
			continue
		}
		depth := queue_depth(sm)
		for k in ['persist', 'retain', 'nvm_id'] {
			if k in sm {
				errs << '${at} sets `${k}`, which describes a latest value — an event has none; drop it'
			}
		}
		for fname, ft in (sm['fields'] or { toml.Any(map[string]toml.Any{}) }).as_map() {
			if ft.string() == 'RxStatus' || fname == 'lost' || fname == 'valid' {
				errs << "${at} has the field `${fname}` — an event is there or it is not, and what was dropped before it is the handler's `${snake_name(name)}_lost`; drop the field"
			}
		}
		// its size and its field types are every signal's (names.v)
		fields := (sm['fields'] or { toml.Any(map[string]toml.Any{}) }).as_map()
		size := signal_struct_size(fields.values().map(it.string()))

		e := ends[name] or { SigEnds{} }
		from_part := if e.from in thread_part { thread_part[e.from] or { '' } } else { e.from }
		to_part := if e.to in thread_part { thread_part[e.to] or { '' } } else { e.to }
		for ep in [e.from, e.to] {
			if ep == 'io' {
				errs << '${at} names `io` — an io point is a level sampled on its period, not an event'
			} else if ep in bus_names && bus_is_eth(doc, ep) {
				errs << '${at} names eth bus "${ep}" — events over SOME/IP are not queued yet; only a CAN bus can bring one'
			}
		}
		if e.to in bus_names {
			errs << '${at} goes to bus "${e.to}" — a sent frame carries the latest value; queued sending is not generated yet, so read it with a handler on this node'
		}
		mut sats := []string{} // the satellite partitions it has an end in
		for p in [from_part, to_part] {
			if own_image[p] or { false } && p !in sats {
				sats << p
				if !(generated[p] or { false }) {
					errs << '${at} has an end in partition "${p}", a hand-written satellite (external = true) — a queue between cores is generated for image = partitions only'
				}
			}
		}
		if sats.len > 1 {
			errs << '${at} goes from satellite "${sats[0]}" to satellite "${sats[1]}" — a queue between cores has the owner\'s image at one end; pass the event on with a handler there'
		}

		writers := handlers.filter(name in it.writes)
		mut wthreads := []string{}
		for w in writers {
			if w.thread !in wthreads {
				wthreads << w.thread
			}
		}
		if wthreads.len > 1 {
			errs << '${at} is sent from ${wthreads.len} threads (${wthreads.join(', ')}) — a queue has one producer thread; give each its own signal'
		}
		if e.from in bus_names {
			if writers.len > 0 {
				errs << '${at} is received from bus "${e.from}", and fb "${writers[0].fb}" sends it too — a queue has one producer'
			}
		} else {
			if writers.len == 0 {
				errs << '${at} is sent by no fb — list it in the `writes` of the handler that sends it'
			}
			staged[name] = '${depth} x ${size}'
			staged_bytes[name] = depth * size
		}

		readers := handlers.filter(name in it.reads || it.on == name)
		takers := readers.filter(it.on == name || it.service)
		if takers.len == 0 {
			errs << '${at} runs no handler — its reader is a handler with on = "${name}" (REQ-EVQ-004), or a [[service]]'
		} else if takers.len > 1 {
			errs << '${at} runs ${takers.len} handlers (${takers.map(it.at).join(', ')}) — an event is taken by one; send each its own signal'
		}
		for t in takers.filter(it.service) {
			if sats.len > 0 && from_part != to_part {
				errs << '${at} is sent on another core than the service that takes it, ${t.at} — a queue wakes no service across cores; take it in an fb\'s handler (on = "${name}"), which looks each tick'
			}
		}
		for r in readers {
			if r.on != name && !r.service {
				errs << 'handler ${r.at} reads ${at} — an event is taken by the one handler it runs (on = "${name}"); keep what this one needs in the fb\'s state, or send it a latest-value signal'
			}
		}
	}

	// one Out port holds every queue its handler sends to, so they are bounded together
	for h in handlers {
		mut total := 0
		mut held := []string{}
		for w in h.writes {
			if w in staged {
				total += staged_bytes[w]
				held << '${w} ${staged[w]}'
			}
		}
		if total > queue_staged_max {
			errs << "handler ${h.at} holds ${total} bytes of events in its Out port (${held.join(', ')}), which every run of it clears — at most ${queue_staged_max}; a shorter queue or a smaller event"
		}
	}

	mut ports := map[string]string{} // struct base name -> the handler that has it
	for h in handlers {
		if h.on == '' {
			ports[h.ports] = h.at
		}
	}
	for h in handlers {
		if h.on == '' {
			continue
		}
		if h.on !in declared {
			errs << 'handler ${h.at} runs on "${h.on}", which is no [[signal]]'
			continue
		}
		if h.on !in queued {
			errs << 'handler ${h.at} runs on "${h.on}", which carries its latest value — give the signal queue = N so that each arrival is one event'
			continue
		}
		if h.on !in h.reads {
			errs << 'handler ${h.at} runs on "${h.on}" and does not list it in `reads` — the event is its input'
		}
		if prev := ports[h.ports] {
			errs << 'handler ${h.at} takes the port names ${h.ports}In / ${h.ports}Out, which ${prev} has — rename the fb or the signal'
		}
		ports[h.ports] = h.at
		lost := snake_name(h.on) + '_lost'
		for r in h.reads {
			if snake_name(r) == lost {
				errs << 'handler ${h.at} reads "${r}", whose port `${lost}` is the count of "${h.on}" events lost — rename the signal'
			}
		}
		for sg in toml_arr(doc, 'signal') {
			sm := sg.as_map()
			if 'persist' in sm && str_of(sm, 'name') in h.writes {
				errs << 'handler ${h.at} writes persistent signal "${str_of(sm, 'name')}" and runs once per event — the journal\'s wear is checked against a period (docs/nvm.md); write it in a periodic handler'
			}
		}
		for f in toml_arr(doc, 'fault') {
			fm := f.as_map()
			if str_of(fm, 'from') == h.at {
				errs << 'fault "${str_of(fm, 'name')}" is tested by ${h.at}, which runs only when an event arrives — a fault is tested on a period; test it in a periodic handler, on state this one keeps'
			}
		}
		for rt in routine_names(doc) {
			if routine_request(rt) in h.reads || routine_result(rt) in h.writes {
				errs << 'routine "${rt}" is run by ${h.at}, which runs only when an event arrives — a routine is stepped on a period'
			}
		}
	}
	errs << queue_other_users(doc, queued)
	return errs
}

// queue_other_users: anything but a [[signal]] and an FB naming a queued signal — a live [[did]], a
// fault's signal, [nm] demand, a display field, a route — reads a latest value, and an event has
// none. Asked of the whole document, so a table added later is refused until it is taught events.
fn queue_other_users(doc toml.Doc, queued map[string]bool) []string {
	mut errs := []string{}
	if queued.len == 0 {
		return errs
	}
	for table, v in doc.to_any().as_map() {
		if table !in ['signal', 'fb', 'service', 'partition', 'bus'] {
			find_queue_name(v, table, queued, mut errs)
		}
	}
	return errs
}

// keys whose text names something else (a frame, a thread, a table's own name) or is prose
const queue_other_names = ['name', 'frame', 'bus', 'thread', 'producer', 'consumer', 'label', 'title',
	'text', 'description', 'comment']

fn find_queue_name(v toml.Any, path string, queued map[string]bool, mut errs []string) {
	if v is map[string]toml.Any {
		for k, e in v {
			if k !in queue_other_names && '${path}.${k}' != 'fault.from' { // an FB's handler
				find_queue_name(e, '${path}.${k}', queued, mut errs)
			}
		}
	} else if v is []toml.Any {
		for e in v {
			find_queue_name(e, path, queued, mut errs)
		}
	} else if v is string {
		name := v.all_before('.')
		if name in queued {
			errs << '${path} names queued signal "${name}" — it needs a latest value, and an event has none; publish one from the handler the event runs'
		}
	}
}

fn bus_is_eth(doc toml.Doc, bus string) bool {
	bm := (doc.value_opt('bus') or { return false }).as_map()
	return str_of((bm[bus] or { return false }).as_map(), 'kind') == 'eth'
}
