module main

// The tel segment's events the bench decodes at fixed offsets, as BOTH ends lower them from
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

fn lowered(node string) []ecumodel.EthLayoutCell {
	out := os.join_path(os.vtmp_dir(), 'tel_layout_${os.getpid()}')
	os.mkdir_all(out) or { panic(err) }
	defer {
		os.rmdir_all(out) or {}
	}
	sysgen := sysmodel.tool_binary('sysgen') or { panic(err) }
	sys := os.join_path(repo, 'examples', 'system_full', 'system.toml')
	r := os.exec([sysgen, sys, '--out', out])
	assert r.exit_code == 0, r.output
	doc := toml.parse_file(os.join_path(out, 'gen-${node}.toml')) or { panic(err) }
	return ecumodel.eth_layouts(doc)
}

fn cells(layout []ecumodel.EthLayoutCell, frame string) []Cell {
	return layout.filter(it.frame == frame).map(Cell{
		field:  it.field
		offset: it.offset
		width:  it.width
	})
}

// what telem_e2e.lua reads: level byte 1, missed bytes 2..3 (LE), verdict byte 4 (Lua is 1-based)
const safe_status = [Cell{'level', 0, 1}, Cell{'missed', 1, 2}, Cell{'verdict', 3, 1}]
// what telem_e2e.lua sends: level at 0, the E2E counter at 1 and CRC at 2 (system.toml's e2e)
const cmd_safe = [Cell{'level', 0, 1}]
// what power_modes.lua reads of PowerStatus: compute @0 and edge @5 (u32 LE), demand @4, keep @9,
// mode @10, reasons @11, wake @12 (u16 LE)
const power_status = [Cell{'compute', 0, 4}, Cell{'demand', 4, 1}, Cell{'edge', 5, 4},
	Cell{'keep', 9, 1}, Cell{'mode', 10, 1}, Cell{'reasons', 11, 1}, Cell{'wake', 12, 2}]

fn test_both_ends_lower_the_layout_the_bench_decodes() {
	for node in ['telem', 'tester'] {
		layout := lowered(node)
		assert cells(layout, 'BenchSafeStatus') == safe_status, '${node}: BenchSafeStatus'
		assert cells(layout, 'BenchCmdSafe') == cmd_safe, '${node}: BenchCmdSafe'
	}
	for node in ['sysnode', 'tester'] {
		assert cells(lowered(node), 'PowerStatusEvent') == power_status, '${node}: PowerStatusEvent'
	}
}
