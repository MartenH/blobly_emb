module ecumodel

import toml
import tools.cfgschema

// The watchdog (docs/watchdog.md): whether a node has one, and how long each of its threads may go
// without finishing a pass before the ECU is reset. The one statement of both; loom2v emits what it
// says (tools/loom2v/gen_watch.v).

// watch_floor_ms: the shortest limit a thread gets without asking for a shorter one. Two periods of a
// fast handler are less than a slow pass of a higher thread may take from it.
pub const watch_floor_ms = 100

// watch_service_min_ms: the shortest a service can be judged by. It passes at every look at its queues,
// at most 100 ms apart while it waits (loom2v service_nap_ms), and one nap may start late.
pub const watch_service_min_ms = 200

// watch_core_ms: how long the second core's sign of life may stand still. That core moves it at every tick of
// its kernel (boards/common/watchdog_sat.c), so what it says does not depend on what its threads do.
pub const watch_core_ms = 100

// Watchdog is a node's [watchdog].
pub struct Watchdog {
pub:
	on         bool
	timeout_ms int // the hardware watchdog's
	comm_ms    int // the comm and the SOME/IP thread's limit
}

// watchdog_of: on where the image has a kernel to judge its threads by, unless the node says otherwise
pub fn watchdog_of(doc toml.Doc) Watchdog {
	w := (doc.value_opt('watchdog') or { toml.Any(map[string]toml.Any{}) }).as_map()
	return Watchdog{
		on:         has_kernel(doc) && (w['enabled'] or { toml.Any(true) }).bool()
		timeout_ms: watch_int(w, 'timeout_ms')
		comm_ms:    watch_int(w, 'comm_ms')
	}
}

fn watch_int(w map[string]toml.Any, name string) int {
	return int((w[name] or { toml.Any(cfgschema.ecu.key('watchdog', name).default_int()) }).int())
}

fn has_kernel(doc toml.Doc) bool {
	target := (doc.value_opt('target') or { toml.Any(map[string]toml.Any{}) }).as_map()
	return str_of(target, 'kind') == 'threadx'
}

// watched_core: the partition on the second core whose sign of life the main core watches, '' = none. A
// generated image has one; one written by hand says so itself (`watched`).
pub fn watched_core(doc toml.Doc) string {
	for p in toml_arr(doc, 'partition') {
		pm := p.as_map()
		if str_of(pm, 'image') != '' || (pm['watched'] or { toml.Any(false) }).bool() {
			return str_of(pm, 'name')
		}
	}
	return ''
}

// watch_limit_ms: what a thread may take that states no limit: two periods, `period_ms` its fastest
// work's, or its turn's where that is longer (turn_ms)
pub fn watch_limit_ms(period_ms int) int {
	return if 2 * period_ms > watch_floor_ms { 2 * period_ms } else { watch_floor_ms }
}

// watch_limits: how long each application thread may be silent, ms, by thread; 0 = not judged. A
// thread of FBs passes at every tick, so what it states or is given covers its longest pass and what
// higher threads take from it.
pub fn watch_limits(doc toml.Doc) map[string]int {
	mut out := map[string]int{}
	fastest := fastest_handlers(doc)
	tick := tick_ms(doc)
	for p in toml_arr(doc, 'partition') {
		for t in arr_of(p.as_map(), 'thread') {
			tm := t.as_map()
			thr := str_of(tm, 'name')
			out[thr] = if v := tm['deadline_ms'] {
				int(v.int())
			} else {
				watch_limit_ms(turn_ms(fastest, thr, tick))
			}
		}
	}
	for s in toml_arr(doc, 'service') {
		sm := s.as_map()
		out[str_of(sm, 'thread')] = int((sm['deadline_ms'] or { toml.Any(0) }).int())
	}
	return out
}

// tick_ms: a thread of FBs turns its loop once, then sleeps as long as this
fn tick_ms(doc toml.Doc) int {
	target := (doc.value_opt('target') or { toml.Any(map[string]toml.Any{}) }).as_map()
	ms := int((target['tick_ms'] or { toml.Any(1) }).int())
	return if ms > 1 { ms } else { 1 }
}

// turn_ms: how far apart a thread's looks at its work are, at the least: its fastest handler's period,
// or the scheduler's tick where that is slower or no handler has a period
fn turn_ms(fastest map[string]int, thr string, tick int) int {
	period := fastest[thr] or { 0 }
	return if period > tick { period } else { tick }
}

// fastest_handlers: the shortest period of each thread's FBs, ms. A thread whose handlers all run on
// events has none.
fn fastest_handlers(doc toml.Doc) map[string]int {
	mut out := map[string]int{}
	for f in toml_arr(doc, 'fb') {
		fm := f.as_map()
		thr := str_of(fm, 'thread')
		for h in arr_of(fm, 'handler') {
			period := int((h.as_map()['period_ms'] or { continue }).int())
			if period > 0 && period < out[thr] or { period + 1 } {
				out[thr] = period
			}
		}
	}
	return out
}

// validate_watchdog: [watchdog], and the `deadline_ms` of each thread and service.
fn validate_watchdog(doc toml.Doc) []string {
	mut errs := []string{}
	wv := doc.value_opt('watchdog') or { toml.Any(map[string]toml.Any{}) }
	if wv !is map[string]toml.Any {
		return ['`watchdog` must be a table: [watchdog]']
	}
	w := wv.as_map()
	enabled := w['enabled'] or { toml.Any(true) }
	if enabled !is bool {
		errs << '[watchdog] enabled must be true or false'
	} else if 'enabled' in w && enabled.bool() && !has_kernel(doc) {
		errs << '[watchdog] needs [target] kind = "threadx": it is judged in the kernel\'s tick, and this node has none'
	}
	for name in ['timeout_ms', 'comm_ms'] {
		errs << whole_ms(w, 'watchdog', name, '[watchdog]')
	}

	errs << validate_watched(doc)
	fastest := fastest_handlers(doc)
	tick := tick_ms(doc)
	mut serves := map[string]string{} // thread -> its service
	for s in toml_arr(doc, 'service') {
		sm := s.as_map()
		name := str_of(sm, 'name')
		at := 'service "${name}"'
		serves[str_of(sm, 'thread')] = name
		if v := sm['deadline_ms'] {
			bad := whole_ms(sm, 'service', 'deadline_ms', at)
			errs << bad
			if bad.len == 0 && v.int() > 0 && v.int() < watch_service_min_ms {
				errs << '${at} deadline_ms = ${v.int()} is shorter than ${watch_service_min_ms}: while it waits it shows it is alive every 100 ms; 0 = it is not judged'
			}
		} else if watchdog_of(doc).on {
			errs << '${at} needs deadline_ms: how long one piece of its work may take before the watchdog calls it hung and resets the ECU; 0 = it is not judged'
		}
	}
	for p in toml_arr(doc, 'partition') {
		for t in arr_of(p.as_map(), 'thread') {
			tm := t.as_map()
			if 'deadline_ms' !in tm {
				continue
			}
			thr := str_of(tm, 'name')
			at := 'thread "${thr}"'
			bad := whole_ms(tm, 'thread', 'deadline_ms', at)
			if bad.len > 0 {
				errs << bad
				continue
			}
			ms := tm['deadline_ms'] or { continue }.int()
			if svc := serves[thr] {
				errs << '${at} runs service "${svc}" — state deadline_ms on the [[service]], whose work it is the limit of'
			} else if written_by_hand(p.as_map()) {
				errs << '${at} is in an image written by hand (external = true), which nothing here gives a deadline_ms to'
			} else if ms < 2 * turn_ms(fastest, thr, tick) {
				of := if turn_ms(fastest, thr, tick) == fastest[thr] or { 0 } {
					'two periods of its fastest handler (${fastest[thr]} ms)'
				} else {
					'two ticks ([target] tick_ms = ${tick})'
				}
				errs << '${at} deadline_ms = ${ms} is shorter than ${of}'
			}
		}
	}
	return errs
}

// written_by_hand: this partition's image is on another core and none of the generator's
fn written_by_hand(partition map[string]toml.Any) bool {
	return str_of(partition, 'image') == '' && (partition['external'] or { toml.Any(false) }).bool()
}

// validate_watched: which second core the main core watches. Its sign of life is one word (xcore_map.h).
fn validate_watched(doc toml.Doc) []string {
	mut errs := []string{}
	mut watched := map[int]string{} // a core -> its image; two on one core are refused by the generator
	for p in toml_arr(doc, 'partition') {
		pm := p.as_map()
		name := str_of(pm, 'name')
		core := (pm['core'] or { toml.Any(0) }).int()
		by_hand := written_by_hand(pm)
		v := pm['watched'] or {
			if by_hand && watchdog_of(doc).on {
				errs << 'partition "${name}" is an image written by hand (external = true) and needs `watched`: true = it calls xcore_alive (boards/common/xcore_map.h) at every tick, and the main core resets the ECU when it stops; false = nobody notices when it hangs'
			}
			if str_of(pm, 'image') != '' {
				watched[core] = name
			}
			continue
		}
		if v !is bool {
			errs << 'partition "${name}" watched must be true or false'
		} else if !by_hand {
			errs << 'partition "${name}" watched is for an image written by hand (external = true): every other partition is watched where [watchdog] is on'
		} else if v.bool() {
			watched[core] = name
		}
	}
	if watchdog_of(doc).on && watched.len > 1 {
		errs << '[watchdog] watches one second core, and partitions ${watched.values().map('"${it}"').join(', ')} are images on cores of their own'
	}
	return errs
}

// whole_ms: `name` of table `ctx`, where it stands, is an integer in its schema's range
fn whole_ms(m map[string]toml.Any, ctx string, name string, at string) []string {
	v := m[name] or { return []string{} }
	key := cfgschema.ecu.key(ctx, name)
	if v !is i64 || !key.in_range(v.i64()) {
		return ['${at} ${name} must be an integer ${key.min}..${key.max} (ms)']
	}
	return []string{}
}
