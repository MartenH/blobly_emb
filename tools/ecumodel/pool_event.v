module ecumodel

import toml

// A pool event: a SOME/IP event whose payload is a block of a [[bulk]] pool (docs/someip.md "Blocks from
// a pool"). A service holds one end of the pool and the Ethernet thread the other, so the bus is named
// where a service's thread would be, and the [[frame]] names the pool in place of its signals.

// pool_event_max: the largest buffer such a pool may have: event_max, up to the multiple of 32 a buffer is.
// The ends hold a block in it to event_max.
pub const pool_event_max = (event_max + 31) / 32 * 32

// pool_event_end: the end of pool `name` the eth bus holds: 'consumer' for one that is sent, 'producer'
// for one that is received, '' when the bus holds none or both.
fn pool_event_end(doc toml.Doc, name string) string {
	eth := eth_bus_of(doc)
	if eth == '' {
		return ''
	}
	for b in toml_arr(doc, 'bulk') {
		bm := b.as_map()
		if str_of(bm, 'name') != name {
			continue
		}
		sent := str_of(bm, 'consumer') == eth
		received := str_of(bm, 'producer') == eth
		return if sent == received {
			''
		} else if sent {
			'consumer'
		} else {
			'producer'
		}
	}
	return ''
}

// pool_event_rules: what one [[frame]] with a `pool` may say.
fn pool_event_rules(doc toml.Doc, fm map[string]toml.Any) []string {
	mut errs := []string{}
	fname := str_of(fm, 'name')
	pool := str_of(fm, 'pool')
	end := pool_event_end(doc, pool)
	if end == '' {
		errs << 'eth frame "${fname}" carries the blocks of pool "${pool}", but no [[bulk]] of that name has bus "${eth_bus_of(doc)}" at one end — as its `consumer` to send them, as its `producer` to receive them'
	}
	for key, why in {
		'signals': 'its payload is the block, whose bytes the service lays out'
		'tx':      'each block is sent once, when it is published'
		'rx':      'the service that takes the blocks sees for itself when none comes'
		'e2e':     'Profile 1 protects at most ${e2e_event_max} bytes: put a check in the block'
		'secoc':   'SecOC on eth is not defined'
	} {
		if key in fm {
			errs << 'eth frame "${fname}" has a `pool`, so it takes no `${key}` — ${why}'
		}
	}
	if end == 'consumer' && 'group' in fm && 'peer' in fm {
		errs << 'eth frame "${fname}" is sent to its `group`, so it has no `peer` — a received one has both: the group it arrives on, and the one node it is accepted from'
	}
	return errs
}

// validate_pool_events: the pools with the eth bus at an end: a service at the other, one event each,
// and a buffer that one event carries.
fn validate_pool_events(doc toml.Doc) []string {
	mut errs := []string{}
	eth := eth_bus_of(doc)
	if eth == '' {
		return errs
	}
	services := service_threads(doc)
	for b in toml_arr(doc, 'bulk') {
		bm := b.as_map()
		pool := str_of(bm, 'name')
		prod := str_of(bm, 'producer')
		cons := str_of(bm, 'consumer')
		if prod != eth && cons != eth {
			continue
		}
		if prod == cons {
			errs << 'bulk pool "${pool}" has bus "${eth}" at both ends — a service holds one of them'
			continue
		}
		other := if prod == eth { cons } else { prod }
		if other !in services {
			errs << 'bulk pool "${pool}" has bus "${eth}" at one end, so the other is the thread of a [[service]], and "${other}" is not one'
		}
		mut events := []string{}
		for f in toml_arr(doc, 'frame') {
			fm := f.as_map()
			if str_of(fm, 'bus') == eth && str_of(fm, 'pool') == pool {
				events << str_of(fm, 'name')
			}
		}
		if events.len != 1 {
			what := if events.len == 0 { 'none' } else { events.join(', ') }
			errs << 'bulk pool "${pool}" has bus "${eth}" at one end, so exactly one [[frame]] of that bus carries it with `pool = "${pool}"` (found: ${what})'
		}
		if v := bm['bufsz'] {
			if v is i64 && v > pool_event_max {
				errs << 'bulk pool "${pool}" bufsz ${v}: its buffers travel as SOME/IP events, which carry at most ${event_max} bytes — ${pool_event_max} is the smallest buffer that holds one'
			}
		}
	}
	return errs
}
