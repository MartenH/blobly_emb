module main

import toml

// [[did]] can_errors = "<bus>" (docs/diagnostics.md "DIDs"): what the CAN driver counted on one bus,
// written into the server's table by the thread that owns that bus's channel. The record is
// comm/uds/can_errors.v's.

// parse_can_errors_did: the bus whose counts a [[did]] reports, '' = it is another kind of row.
fn parse_can_errors_did(m map[string]toml.Any, id int) string {
	v := m['can_errors'] or { return '' }
	bus := v.string()
	if bus == '' {
		panic('loom2v: [[did]] 0x${id.hex()}: can_errors names the CAN bus whose counts it reports — it is empty')
	}
	for k in ['ascii', 'bytes', 'signal', 'writable', 'param', 'param_status', 'tx_saturations',
		'crash', 'write'] {
		if k in m {
			panic('loom2v: [[did]] 0x${id.hex()} is the error counts of CAN bus "${bus}", which the driver keeps and a tester only reads — `${k}` has no place there')
		}
	}
	return bus
}

// can_errors_channel: the channel of `bus` in the thread that serves the node's diagnostics, '' = it
// has none. On the host and on bare metal each bus has a bridge of its own, and one of them serves; on
// a ThreadX image the comm thread serves, and drives every CAN bus this core opens.
fn can_errors_channel(m Model, bus string) string {
	if !m.target.threadx {
		return if m.isotp_conns.any(it.bus == bus) { 'st.chan' } else { '' }
	}
	if bus == m.telem.bus || bus in gateway_extra_buses(m) {
		return gw_var(bus, m.telem.bus)
	}
	return ''
}

// validate_can_errors refuses a row whose counts the server could never answer, by the bus it names.
fn validate_can_errors(m Model) {
	mut seen := map[string]int{}
	for d in m.dids {
		bus := d.can_errors
		if bus == '' {
			continue
		}
		what := 'loom2v: [[did]] 0x${d.id.hex()} can_errors = "${bus}"'
		if bus !in m.buses {
			panic('${what}: no [bus.${bus}] is declared')
		}
		if (m.bus_kind[bus] or { 'can' }) != 'can' {
			panic('${what}: that is no CAN bus — the counts are the CAN driver\'s')
		}
		if (m.part.bus_part[bus] or { '' }) != '' {
			panic('${what}: the second core drives that bus, and its counts stay there — the diagnostic server on the first core cannot read them yet')
		}
		if m.isotp_conns.len == 0 {
			panic("${what} needs the node's diagnostic server — an [isotp] connection")
		}
		if bus in seen {
			panic('${what}: 0x${seen[bus].hex()} reports that bus already — one bus, one row')
		}
		seen[bus] = d.id
		if can_errors_channel(m, bus) == '' {
			why := if m.target.threadx {
				'the comm thread, which serves the node\'s diagnostics, opens [telemetry].bus "${m.telem.bus}" and the buses it routes on (${route_buses_text(gateway_extra_buses(m))})'
			} else {
				'each bus has a bridge of its own here, and the one that serves the node\'s diagnostics is on "${m.isotp_conns[0].bus}"'
			}
			panic('${what}: ${why}')
		}
	}
}

// can_errors_did_lines: each bus's counts written into the records of the server `srv`, once a pass.
fn can_errors_did_lines(m Model, srv string, ind string) []string {
	mut out := []string{}
	for i, d in m.dids {
		if d.can_errors == '' {
			continue
		}
		ch := can_errors_channel(m, d.can_errors)
		out << '${ind}${srv}.set_can_errors(${i}, ${ch}.rx_overruns(), ${ch}.busoff_recoveries()) // ${d.can_errors}'
	}
	return out
}
