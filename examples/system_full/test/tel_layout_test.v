module main

// The tel segment's events the bench decodes at fixed offsets, as every end lowers them from
// system.toml: telem's E2E command / status pair, and sysnode's PowerStatus. An event's
// payload is laid out by ecumodel.eth_layouts — signals in list order, fields NAME-SORTED — so
// renaming a SafeStatus field moves its bytes. telem_e2e.lua decodes BenchSafeStatus and builds
// BenchCmdSafe at fixed offsets; this pins those offsets to what the generator derives from the
// committed system.toml, so a rename fails here and not on the bench.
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
	out := os.join_path(os.vtmp_dir(), 'tel_layout_${os.getpid()}')
	os.mkdir_all(out) or { panic(err) }
	defer {
		os.rmdir_all(out) or {}
	}
	sysgen := sysmodel.tool_binary('sysgen') or { panic(err) }
	sys := os.join_path(repo, 'examples', 'system_full', 'system.toml')
	r := os.exec([sysgen, sys, '--out', out])
	assert r.exit_code == 0, r.output
	mut docs := map[string]toml.Doc{}
	for node in ['sysnode', 'telem', 'tester'] {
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

// what telem_e2e.lua reads: level byte 1, missed bytes 2..3 (LE), verdict byte 4 (Lua is 1-based)
const safe_status = [Cell{'level', 0, 1}, Cell{'missed', 1, 2}, Cell{'verdict', 3, 1}]
// what telem_e2e.lua sends: level at 0, the E2E counter at 1 and CRC at 2 (system.toml's e2e)
const cmd_safe = [Cell{'level', 0, 1}]
// what power_modes.lua reads of PowerStatus, and nodes/telem/test/test_telem.py sends: compute @0 and
// edge @5 (u32 LE), demand @4, keep @9, mode @10, reasons @11, wake @12 (u16 LE)
const power_status = [Cell{'compute', 0, 4}, Cell{'demand', 4, 1}, Cell{'edge', 5, 4},
	Cell{'keep', 9, 1}, Cell{'mode', 10, 1}, Cell{'reasons', 11, 1}, Cell{'wake', 12, 2}]

// the group system.toml sends PowerStatusEvent to
const power_group = '239.77.0.1:30490'

fn test_both_ends_lower_the_layout_the_bench_decodes() {
	docs := lowered()
	for node in ['telem', 'tester'] {
		doc := docs[node] or { panic(node) }
		assert cells(doc, 'BenchSafeStatus') == safe_status, '${node}: BenchSafeStatus'
		assert cells(doc, 'BenchCmdSafe') == cmd_safe, '${node}: BenchCmdSafe'
	}
}

// The gateway sends PowerStatus to one multicast group: telem and the tester both join it, and the
// bench's project and script listen there. Each receiver takes it from the gateway alone.
fn test_power_status_reaches_telem_and_the_bench_by_one_group() {
	docs := lowered()
	gw := docs['sysnode'] or { panic('sysnode') }
	gateway := '${gw.value('bus.eth0.interface').string()}:${gw.value('someip.port').int()}'
	for node in ['sysnode', 'telem', 'tester'] {
		doc := docs[node] or { panic(node) }
		assert cells(doc, 'PowerStatusEvent') == power_status, '${node}: PowerStatusEvent'
		for f in doc.value('frame').array() {
			fr := f.as_map()
			if (fr['name'] or { continue }).string() != 'PowerStatusEvent' {
				continue
			}
			assert (fr['group'] or { panic('${node}: no group') }).string() == power_group, node
			peer := (fr['peer'] or { toml.Any('') }).string()
			assert peer == if node == 'sysnode' { '' } else { gateway }, node
		}
	}
	dir := os.join_path(repo, 'examples', 'system_full')
	addr, port := power_group.all_before(':'), power_group.all_after(':')
	lua := os.read_file(os.join_path(dir, 'test', 'power_modes.lua')) or { panic(err) }
	assert lua.contains('STATUS_GROUP, STATUS_PORT = "${addr}", ${port}\n')
	project := os.read_file(os.join_path(dir, 'system_full.blobnet')) or { panic(err) }
	row := project.all_after('- name: tel_group')
	assert row.contains('address: "0.0.0.0:${port}"') && row.contains('group: "${addr}"'), row
}
