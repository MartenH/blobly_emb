module main

// The eth_net segment's event the bench decodes at fixed offsets, as both ends lower it from
// system.toml: h735_node's PowerStatus. An event's payload is laid out by ecumodel.eth_layouts —
// signals in list order, fields NAME-SORTED — so renaming a field moves its bytes.
// power_modes.lua decodes it at fixed offsets; this pins those offsets to what the generator
// derives from the committed system.toml, so a rename fails here and not on the bench.
import os
import toml
import tools.ecumodel
import tools.sysmodel

const repo = os.real_path(os.join_path(os.dir(@FILE), '..', '..', '..'))

struct Cell {
	field  string
	offset int
	width  int
}

// every node's lowered config, from one run of sysgen
fn lowered() map[string]toml.Doc {
	out := os.join_path(os.vtmp_dir(), 'eth_net_layout_${os.getpid()}')
	os.mkdir_all(out) or { panic(err) }
	defer {
		os.rmdir_all(out) or {}
	}
	sysgen := sysmodel.tool_binary('sysgen') or { panic(err) }
	sys := os.join_path(repo, 'examples', 'system_full', 'system.toml')
	r := os.exec([sysgen, sys, '--out', out])
	assert r.exit_code == 0, r.output
	mut docs := map[string]toml.Doc{}
	for node in ['h735_node', 'tester_node'] {
		docs[node] = toml.parse_file(os.join_path(out, 'gen-${node}.toml')) or { panic(err) }
	}
	return docs
}

fn cells(doc toml.Doc, frame string) []Cell {
	return ecumodel.eth_layouts(doc).filter(it.frame == frame).map(Cell{
		field:  it.field
		offset: it.offset
		width:  it.width
	})
}

// what power_modes.lua reads of PowerStatus: compute @0 and edge @5 (u32 LE), demand @4, keep @9,
// mode @10, reasons @11, wake @12 (u16 LE)
const power_status = [Cell{'compute', 0, 4}, Cell{'demand', 4, 1}, Cell{'edge', 5, 4},
	Cell{'keep', 9, 1}, Cell{'mode', 10, 1}, Cell{'reasons', 11, 1}, Cell{'wake', 12, 2}]

// the group system.toml sends PowerStatusEvent to
const power_group = '239.77.0.1:30490'

// The gateway sends PowerStatus to one multicast group: the tester joins it, and the
// bench's project and script listen there. The tester takes it from the gateway alone.
fn test_power_status_reaches_the_bench_by_one_group() {
	docs := lowered()
	gw := docs['h735_node'] or { panic('h735_node') }
	gateway := '${gw.value('bus.eth0.interface').string()}:${gw.value('someip.port').int()}'
	for node in ['h735_node', 'tester_node'] {
		doc := docs[node] or { panic(node) }
		assert cells(doc, 'PowerStatusEvent') == power_status, '${node}: PowerStatusEvent'
		for f in doc.value('frame').array() {
			fr := f.as_map()
			if (fr['name'] or { continue }).string() != 'PowerStatusEvent' {
				continue
			}
			assert (fr['group'] or { panic('${node}: no group') }).string() == power_group, node
			// an event names its sender only where that is not the segment peer
			peer := (fr['peer'] or { doc.value('someip.peer') }).string()
			assert node == 'h735_node' || peer == gateway, node
		}
	}
	dir := os.join_path(repo, 'examples', 'system_full')
	addr, port := power_group.all_before(':'), power_group.all_after(':')
	lua := os.read_file(os.join_path(dir, 'test', 'power_modes.lua')) or { panic(err) }
	assert lua.contains('STATUS_GROUP, STATUS_PORT = "${addr}", ${port}\n')
	project := os.read_file(os.join_path(dir, 'system_full.blobnet')) or { panic(err) }
	row := project.all_after('- name: eth_net_group')
	assert row.contains('address: "0.0.0.0:${port}"') && row.contains('group: "${addr}"'), row
}
