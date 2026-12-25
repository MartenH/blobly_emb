module ecumodel

import toml
import tools.cfgschema

// Services (docs/service-threads.md): application code that runs when data arrives, or after
// `wait_ms`, on a thread of its own. The rules a document alone settles, and the ONE place a
// [[service]] becomes what the rest of the tools already understand: an application unit on a
// thread, whose one entry point reads and writes signals.

pub const service_entry = 'on_wake'

// service_max: the wake cells a node has (boards/common/service.c SERVICE_N, osal_native.h
// BLOB_SERVICE_N)
pub const service_max = 8

// app_units: every application unit of the node, the Function Blocks and then the services. A service is
// given the shape of an [[fb]] with the one handler `on_wake`, whose period is the longest it waits.
// Whoever asks which code reads or writes a signal, or runs on a thread, asks this and not [[fb]].
pub fn app_units(doc toml.Doc) []toml.Any {
	mut out := toml_arr(doc, 'fb')
	for s in toml_arr(doc, 'service') {
		sm := s.as_map()
		mut h := {
			'name': toml.Any(service_entry)
		}
		for from, to in {
			'wait_ms': 'period_ms'
			'reads':   'reads'
			'writes':  'writes'
		} {
			if v := sm[from] {
				h[to] = v
			}
		}
		mut u := {
			'service': toml.Any(true)
			'handler': toml.Any([toml.Any(h)])
		}
		for k in ['name', 'thread', 'stack'] {
			if v := sm[k] {
				u[k] = v
			}
		}
		out << toml.Any(u)
	}
	return out
}

// is_service: an entry of app_units that came from a [[service]]
pub fn is_service(um map[string]toml.Any) bool {
	return (um['service'] or { toml.Any(false) }).bool()
}

struct ThreadPlace {
	part string
	core int
	prio int
}

fn thread_places(doc toml.Doc) map[string]ThreadPlace {
	mut out := map[string]ThreadPlace{}
	for p in toml_arr(doc, 'partition') {
		pm := p.as_map()
		for t in arr_of(pm, 'thread') {
			tm := t.as_map()
			out[str_of(tm, 'name')] = ThreadPlace{
				part: str_of(pm, 'name')
				core: int((pm['core'] or { toml.Any(0) }).int())
				prio: int((tm['priority'] or { toml.Any(10) }).int())
			}
		}
	}
	return out
}

// validate_services: each [[service]] by itself and where it may run. Its queued signals are
// validate_queues', its other signals the same rules' as an FB's.
fn validate_services(doc toml.Doc, mut scope SnakeScope) []string {
	mut errs := []string{}
	services := toml_arr(doc, 'service')
	if services.len == 0 {
		return errs
	}
	if services.len > service_max {
		errs << '${services.len} services — a node has at most ${service_max}'
	}
	places := thread_places(doc)
	own_image := image_partitions_of(doc)
	target := (doc.value_opt('target') or { toml.Any(map[string]toml.Any{}) }).as_map()
	on_host := str_of(target, 'kind') == ''
	if !on_host && str_of(target, 'kind') != 'threadx' {
		errs << '[[service]] needs threads: the host simulation or [target] kind = "threadx" — [target] kind = "${str_of(target, 'kind')}" runs one loop'
	}
	mut fb_threads := map[string]string{} // thread -> an fb on it
	for f in toml_arr(doc, 'fb') {
		fm := f.as_map()
		fb_threads[str_of(fm, 'thread')] = str_of(fm, 'name')
	}
	mut taken := map[string]string{} // thread -> its service
	mut signals := map[string]map[string]toml.Any{}
	for sg in toml_arr(doc, 'signal') {
		signals[str_of(sg.as_map(), 'name')] = sg.as_map()
	}
	wait_key := cfgschema.ecu.key('service', 'wait_ms')
	stack_key := cfgschema.ecu.key('service', 'stack')

	for s in services {
		sm := s.as_map()
		name := str_of(sm, 'name')
		at := 'service "${name}"'
		if 'name' !in sm {
			errs << 'a [[service]] is missing `name`'
		} else if !pascal_ok(name) {
			errs << 'service name "${name}" is not PascalCase ([A-Z][A-Za-z0-9]*) — the one spelling a config name takes'
		} else if e := scope.add(name) {
			errs << e
		}
		wait := sm['wait_ms'] or { toml.Any(0) }
		if wait !is i64 || !wait_key.in_range(wait.i64()) {
			errs << '${at} needs wait_ms, an integer ${wait_key.min}..${wait_key.max}: the longest it waits for data — it always runs again by itself, so a lost wake costs time and never the data'
		}
		if stack := sm['stack'] {
			if stack !is i64 || !stack_key.in_range(stack.i64()) || stack.i64() % 8 != 0 {
				errs << '${at} stack must be an integer ${stack_key.min}..${stack_key.max}, a multiple of 8'
			}
		}
		errs << service_signals(doc, name, sm, signals)
		if on_host {
			for w in arr_of(sm, 'writes') {
				sg := (signals[w.string()] or { map[string]toml.Any{} }).clone()
				tr := str_of(sg, 'transport')
				readers := signal_readers(doc, sg)
				if tr == 'triple' && readers.len > 1 {
					errs << '${at} writes signal "${w.string()}", whose transport is "triple" and which is read by ${readers.join(' and ')} — the triple buffer has one reader; leave `transport` out (it is then the seqlock)'
				}
				if tr == 'double' {
					errs << '${at} writes signal "${w.string()}", whose transport is "double" — that needs the time between two writes to be longer than a read, and a service with events waiting writes again at once; leave `transport` out (it is then the triple buffer, or the seqlock with several readers)'
				}
			}
		}

		thr := str_of(sm, 'thread')
		if 'thread' !in sm {
			errs << '${at} is missing `thread` (thread = "<a [[partition.thread]] of its own>")'
			continue
		}
		place := places[thr] or {
			errs << '${at} names unknown thread "${thr}" (no [[partition.thread]] with that name)'
			continue
		}
		if fb := fb_threads[thr] {
			errs << '${at} shares thread "${thr}" with fb "${fb}" — a service waits, and would stall it; give the service a thread of its own'
			continue
		}
		if other := taken[thr] {
			errs << '${at} shares thread "${thr}" with service "${other}" — one waiting would stall the other; give each a thread of its own'
			continue
		}
		taken[thr] = name
		if own_image[place.part] or { false } {
			errs << '${at} runs in partition "${place.part}", another core\'s image — services are generated for the owner\'s image only'
			continue
		}
		for fthr, fb in fb_threads {
			f := places[fthr] or { continue }
			if own_image[f.part] or { false } {
				continue
			}
			if f.core == place.core && place.prio <= f.prio {
				errs << '${at} runs on thread "${thr}" (priority ${place.prio}), which fb "${fb}"\'s "${fthr}" (${f.prio}) does not preempt — a service takes as long as it takes, so its thread is below every fb\'s on its core: give it a higher number'
			}
			if on_host && f.part == place.part {
				errs << '${at} is in partition "${place.part}" with fb "${fb}" — on the host a partition is one thread; give the service a partition of its own'
			}
		}
		if on_host {
			for othr, other in taken {
				if othr != thr && (places[othr] or { continue }).part == place.part {
					errs << '${at} is in partition "${place.part}" with service "${other}" — on the host a partition is one thread; give each a partition of its own'
				}
			}
		} else if fb_threads.keys().all((places[it] or { ThreadPlace{} }).part != place.part) {
			errs << '${at} runs in partition "${place.part}", which has no fb — on a target the owner\'s image needs one'
		}
	}
	return errs
}

// service_signals: what a service may not read or write, because it runs when it is woken and not
// on a period
fn service_signals(doc toml.Doc, name string, sm map[string]toml.Any, signals map[string]map[string]toml.Any) []string {
	mut errs := []string{}
	at := 'service "${name}"'
	reads := arr_of(sm, 'reads').map(it.string())
	writes := arr_of(sm, 'writes').map(it.string())
	for w in writes {
		if 'persist' in (signals[w] or { map[string]toml.Any{} }) {
			errs << '${at} writes persistent signal "${w}" — the journal\'s wear is checked against a period (docs/nvm.md), and a service has none; write it in a periodic handler'
		}
	}
	for f in toml_arr(doc, 'fault') {
		fm := f.as_map()
		if str_of(fm, 'from').all_before('.') == name {
			errs << 'fault "${str_of(fm, 'name')}" is tested by ${at} — a fault is tested on a period; test it in a periodic handler, on a signal the service writes'
		}
	}
	for rt in routine_names(doc) {
		if routine_request(rt) in reads || routine_result(rt) in writes {
			errs << 'routine "${rt}" is run by ${at} — a routine is stepped on a period; run it in a periodic handler'
		}
	}
	// a queued input has two ports beside it (loom2v gen_queue.v)
	for r in reads {
		if queue_depth(signals[r] or { map[string]toml.Any{} }) == 0 {
			continue
		}
		for other in reads {
			if snake_name(other) in ['${snake_name(r)}_lost', '${snake_name(r)}_new'] {
				errs << '${at} reads "${other}", whose port name `${snake_name(other)}` belongs to queued signal "${r}" — rename the signal'
			}
		}
	}
	return errs
}

// service_threads: thread -> the service on it. A [[bulk]] end that names one is that service's.
fn service_threads(doc toml.Doc) map[string]string {
	mut out := map[string]string{}
	for s in toml_arr(doc, 'service') {
		sm := s.as_map()
		if 'thread' in sm {
			out[str_of(sm, 'thread')] = str_of(sm, 'name')
		}
	}
	return out
}

// bulk_service_ends: who may hold an end of a pool. Application code holds one only in a service: an
// FB's period has no room for a block, and platform code (an end that names a partition) reaches its
// end through the generated functions.
fn bulk_service_ends(doc toml.Doc, pool string, prod string, cons string) []string {
	mut errs := []string{}
	services := service_threads(doc)
	places := thread_places(doc)
	mut part_fb := map[string]string{}
	for f in toml_arr(doc, 'fb') {
		fm := f.as_map()
		part_fb[(places[str_of(fm, 'thread')] or { ThreadPlace{} }).part] = str_of(fm, 'name')
		for end in [prod, cons] {
			if end != '' && end == str_of(fm, 'thread') && end !in services {
				e := 'bulk pool "${pool}" names thread "${end}", which runs fb "${str_of(fm, 'name')}" — an fb does not hold a pool; name the thread of a [[service]], or the partition where platform code holds that end'
				if e !in errs {
					errs << e
				}
			}
		}
	}
	for thr, name in services {
		part := (places[thr] or { continue }).part
		if part !in part_fb && part !in places && (prod == part || cons == part) {
			errs << 'bulk pool "${pool}" names partition "${part}", where only service "${name}" runs — name its thread, "${thr}", for the service to hold that end'
		}
	}
	if prod in services && prod == cons {
		errs << 'bulk pool "${pool}" has service "${services[prod]}" at both ends — a pool carries blocks from one to another'
	}
	if prod !in services && cons !in services {
		return errs
	}
	for b in toml_arr(doc, 'bulk') {
		bm := b.as_map()
		other := str_of(bm, 'name')
		if other == pool {
			break // each pair once
		}
		if snake_name(other) == snake_name(pool) {
			for thr in [str_of(bm, 'producer'), str_of(bm, 'consumer')] {
				if thr in services && thr in [prod, cons] {
					errs << 'bulk pools "${other}" and "${pool}" are both `io.${snake_name(pool)}` to service "${services[thr]}" — rename one'
				}
			}
		}
	}
	return errs
}
