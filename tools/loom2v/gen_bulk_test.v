module main

import os
import tools.sysmodel

// Bulk placement guards: an INTRA-core pool gets a place in the arena its platform owns (comm/bulk); a CROSS-CORE pool
// (producer/consumer on different cores) is placed at a fixed address in the H755 shared window
// so both images address the SAME bytes. The target cross-build is not gated in CI, so the
// codegen is checked here.

// a PartMap with two partitions: `hot` on core 0 (CM7), `cool` on core 1 (CM4, a satellite image).
fn xcore_partmap() PartMap {
	return PartMap{
		core_of:     {
			'hot':  0
			'cool': 1
		}
		thread_part: {
			'hot_t':  'hot'
			'cool_t': 'cool'
		}
		image:       {
			'cool': '../two_core_m4'
		}
	}
}

fn test_bulk_ep_core_resolves_partition_or_thread() {
	pm := xcore_partmap()
	// endpoint may be named by its partition...
	assert bulk_ep_core('hot', pm) == 0
	assert bulk_ep_core('cool', pm) == 1
	// ...or by a thread inside it.
	assert bulk_ep_core('hot_t', pm) == 0
	assert bulk_ep_core('cool_t', pm) == 1
	// unknown endpoint defaults to core 0 (single-image case).
	assert bulk_ep_core('nope', pm) == 0
}

fn test_intra_core_pool_is_in_the_platforms_arena() {
	pm := xcore_partmap()
	pools := [BulkPoolCfg{
		name:     'cam'
		producer: 'hot'
		consumer: 'hot_t' // same core -> intra-core
		bufsz:    64
		nbuf:     2
	}]
	assert !bulk_cross_core(pools[0], pm)
	a := emit_bulk_glue(pools, pm, '').join('\n')
	// an offset into the platform's arena, NOT the shared window, and no memory of its own: both ends
	// write a pool, and neither partition's code may hold it
	assert !a.contains('__global'), a
	assert a.contains('return bulk.at(0, u32(2), u32(64))'), a
	assert !a.contains('xcore_bulk_addr')
	assert !a.contains('#include "xcore.h"')
	// no C include at all in the generated module: one would stop V3 declaring the image's other
	// C functions (the pool API is comm.bulk's, over bulk.h)
	assert !a.contains('#include'), a
	assert bulk_import(pools, pm, '') == ['import comm.bulk // the pool API over boards/common/bulk.h']
	assert bulk_import([]BulkPoolCfg{}, pm, '') == []
}

fn test_cross_core_pool_lives_in_shared_window() {
	pm := xcore_partmap()
	pools := [BulkPoolCfg{
		name:     'lidar'
		producer: 'hot'  // core 0
		consumer: 'cool' // core 1 -> cross-core
		bufsz:    128
		nbuf:     4
	}]
	assert bulk_cross_core(pools[0], pm)
	a := emit_bulk_glue(pools, pm, '').join('\n')
	// no per-image arena — the pool IS the shared window bytes, derived from the platform base
	assert !a.contains('bulk.at('), a
	assert bulk_build_flag(pools, pm, '') == ''
	// generated code stays board-agnostic: it externs the platform seam, never includes a board header
	assert !a.contains('#include "xcore.h"')
	assert a.contains('fn C.xcore_bulk_own(u32) voidptr') && a.contains('fn C.xcore_bulk_sat(u32) voidptr')
	// first (and only) cross-core pool: the part of its producer, the owner, at the start of what the
	// owner writes, and its consumer's at the start of what the satellite writes
	assert a.contains('return bulk.parts(C.xcore_bulk_own(0), C.xcore_bulk_sat(0))'), a
	// the public wrappers still exist and route through the shared ptr
	assert a.contains('pub fn bulk_lidar_init()')
	assert a.contains('bulk.init(bulk_lidar_ptr()')
}

fn test_cross_core_pools_pack_32b_aligned_in_order() {
	pm := xcore_partmap()
	// two cross-core pools, one each way: behind the first's part in either half comes the second's
	pools := [
		BulkPoolCfg{
			name:     'first'
			producer: 'hot'
			consumer: 'cool'
			bufsz:    50 // deliberately non-32-multiple to exercise alignment
			nbuf:     1
		},
		BulkPoolCfg{
			name:     'second'
			producer: 'cool'
			consumer: 'hot'
			bufsz:    32
			nbuf:     1
		},
	]
	tx := (bulk_tx_bytes(1, 50) + 31) & ~31
	rx := bulk_rx_bytes(1)
	assert tx % 32 == 0 && rx % 32 == 0 && tx > rx
	a := emit_bulk_glue(pools, pm, '').join('\n')
	assert a.contains('return bulk.parts(C.xcore_bulk_own(0), C.xcore_bulk_sat(0))'), a
	assert a.contains('return bulk.parts(C.xcore_bulk_sat(${rx}), C.xcore_bulk_own(${tx}))'), a
	// before the satellite is released, the owner takes back the pool it fills and takes nothing of what
	// the satellite left in the other: neither is a write to the satellite's half
	m := Model{
		part: pm
		bulk: pools
	}
	assert bulk_boot_lines(m).map(it.all_before(' //')) == ['\tbulk.retract(bulk_first_ptr())',
		'\tbulk.forget(bulk_second_ptr())']
}

fn test_satellite_emits_only_its_shared_pools_at_the_owner_offset() {
	pm := xcore_partmap()
	pools := [
		// an owner-local pool (both ends on core 0) — must NOT reach the satellite image
		BulkPoolCfg{
			name:     'local'
			producer: 'hot'
			consumer: 'hot_t'
			bufsz:    32
			nbuf:     1
		},
		// a shared pool the satellite is the consumer of — offset is AFTER 'local' is skipped?
		// no: the offset map counts only CROSS-CORE pools, so 'shared' sits at offset 0.
		BulkPoolCfg{
			name:     'shared'
			producer: 'hot'
			consumer: 'cool'
			bufsz:    64
			nbuf:     2
		},
	]
	sat := emit_bulk_glue(pools, pm, 'cool').join('\n')
	// the satellite gets the shared pool — as the CONSUMER ('cool' is the consumer), so it emits
	// the take side, NOT the producer's init/loan/publish (capability split).
	assert sat.contains('pub fn bulk_shared_take(')
	assert sat.contains('pub fn bulk_shared_valid()')
	assert !sat.contains('pub fn bulk_shared_init()')
	assert !sat.contains('pub fn bulk_shared_loan()')
	assert sat.contains('fn C.xcore_bulk_own(u32) voidptr')
	assert !sat.contains('#include "xcore.h"')
	// ...at the SAME offset the owner computed (0 — 'local' is intra-core, not in the window)...
	assert sat.contains('return bulk.parts(C.xcore_bulk_own(0), C.xcore_bulk_sat(0))'), sat
	// ...and NEVER the owner's intra-core global.
	assert !sat.contains('g_bulk_local_arena')
	assert !sat.contains('bulk_local_init')
	// a satellite that touches no shared pool emits nothing at all.
	none_pm := PartMap{
		core_of:     {
			'hot': 0
			'x':   1
		}
		thread_part: {}
	}
	empty := emit_bulk_glue([pools[0]], none_pm, 'x')
	assert empty.len == 0
}

fn test_capability_split_by_role() {
	pm := xcore_partmap()
	// cross-core: producer on the owner (hot/core 0), consumer on the satellite (cool/core 1)
	xfer := [BulkPoolCfg{
		name:     'xfer'
		producer: 'hot'
		consumer: 'cool'
		bufsz:    256
		nbuf:     4
	}]
	owner := emit_bulk_glue(xfer, pm, '').join('\n')
	// the OWNER is the producer: free/publish side only
	assert owner.contains('pub fn bulk_xfer_init()')
	assert owner.contains('pub fn bulk_xfer_loan()')
	assert owner.contains('pub fn bulk_xfer_publish(')
	assert owner.contains('pub fn bulk_xfer_overflows()')
	assert owner.contains('pub fn bulk_xfer_buf(') // shared
	assert !owner.contains('pub fn bulk_xfer_take(')
	assert !owner.contains('pub fn bulk_xfer_release(')
	assert !owner.contains('pub fn bulk_xfer_valid()')

	sat := emit_bulk_glue(xfer, pm, 'cool').join('\n')
	// the SATELLITE is the consumer: take/release side only
	assert sat.contains('pub fn bulk_xfer_valid()')
	assert sat.contains('pub fn bulk_xfer_ready()')
	assert sat.contains('pub fn bulk_xfer_take(')
	assert sat.contains('pub fn bulk_xfer_release(')
	assert sat.contains('pub fn bulk_xfer_buf(') // shared
	assert !sat.contains('pub fn bulk_xfer_init()')
	assert !sat.contains('pub fn bulk_xfer_loan()')
	assert !sat.contains('pub fn bulk_xfer_publish(')

	// an INTRA-core pool has both ends in one image -> the FULL API (both roles).
	intra := [BulkPoolCfg{
		name:     'cam'
		producer: 'hot'
		consumer: 'hot_t'
		bufsz:    64
		nbuf:     2
	}]
	full := emit_bulk_glue(intra, pm, '').join('\n')
	assert full.contains('pub fn bulk_cam_init()') // producer op
	assert full.contains('pub fn bulk_cam_take(') // consumer op
	assert full.contains('pub fn bulk_cam_publish(')
	assert full.contains('pub fn bulk_cam_release(')

	// MIRROR (the real demo's topology): producer on the SATELLITE, consumer on the OWNER.
	// The roles must follow the endpoints, not the owner/satellite kind.
	mir := [BulkPoolCfg{
		name:     'up'
		producer: 'cool' // satellite produces
		consumer: 'hot'  // owner consumes
		bufsz:    128
		nbuf:     2
	}]
	o := emit_bulk_glue(mir, pm, '').join('\n') // owner = CONSUMER
	assert o.contains('pub fn bulk_up_take(')
	assert o.contains('pub fn bulk_up_valid()')
	assert !o.contains('pub fn bulk_up_init()')
	assert !o.contains('pub fn bulk_up_loan()')
	s := emit_bulk_glue(mir, pm, 'cool').join('\n') // satellite = PRODUCER
	assert s.contains('pub fn bulk_up_init()')
	assert s.contains('pub fn bulk_up_loan()')
	assert !s.contains('pub fn bulk_up_take(')
	assert !s.contains('pub fn bulk_up_valid()')
}

fn test_satellite_local_intra_pool_stays_in_the_satellite() {
	// An INTRA-core pool whose endpoints both live in a SATELLITE partition must be emitted by
	// the SATELLITE image (where its FBs run), not dumped into the owner's core-0 BSS.
	pm := xcore_partmap() // 'cool' is core 1 with image = "../two_core_m4"
	pools := [BulkPoolCfg{
		name:     'satcam'
		producer: 'cool'
		consumer: 'cool_t' // both resolve to partition 'cool' (core 1) => intra-core, satellite-owned
		bufsz:    32
		nbuf:     1
	}]
	assert !bulk_cross_core(pools[0], pm)
	// the OWNER must NOT emit it — neither endpoint is an owner-local partition
	owner := emit_bulk_glue(pools, pm, '')
	assert owner.len == 0
	// the SATELLITE emits it, in its own image's arena (intra-core, no shared window)
	sat := emit_bulk_glue(pools, pm, 'cool').join('\n')
	assert sat.contains('return bulk.at(0, u32(1), u32(32))'), sat
	assert sat.contains('pub fn bulk_satcam_init()')
	assert !sat.contains('xcore_bulk_')
}

fn test_owner_and_satellite_agree_on_a_nonzero_shared_offset() {
	// The strong form of the cross-image invariant: a satellite that is an endpoint of ONLY the
	// second cross-core pool must still place it at the owner's NON-ZERO offset (behind the
	// first). Needs a second satellite core so 'first' does not also touch 'cool'.
	pm := PartMap{
		core_of:     {
			'hot':  0
			'cool': 1
			'cold': 2
		}
		thread_part: {}
		image:       {
			'cool': '../a'
			'cold': '../b'
		}
	}
	pools := [
		BulkPoolCfg{
			name:     'first'
			producer: 'hot'
			consumer: 'cold' // core 0 <-> core 2, offset 0 — 'cool' is NOT an endpoint
			bufsz:    64
			nbuf:     2
		},
		BulkPoolCfg{
			name:     'second'
			producer: 'hot'
			consumer: 'cool' // core 0 <-> core 1, sits behind 'first'
			bufsz:    32
			nbuf:     1
		},
	]
	place := 'return bulk.parts(C.xcore_bulk_own(${bulk_tx_bytes(2, 64)}), C.xcore_bulk_sat(${bulk_rx_bytes(2)}))'
	owner := emit_bulk_glue(pools, pm, '').join('\n')
	sat := emit_bulk_glue(pools, pm, 'cool').join('\n')
	// owner and satellite derive 'second' at the SAME non-zero offset
	assert owner.contains(place), owner
	assert sat.contains(place), sat
	// the satellite emits ONLY 'second' (it is not an endpoint of 'first')
	assert sat.contains('bulk_second_ptr')
	assert !sat.contains('bulk_first')
}

fn test_an_images_pools_lie_apart_in_its_arena() {
	pm := xcore_partmap()
	pool := fn (name string, producer string, consumer string, nbuf int, bufsz int) BulkPoolCfg {
		return BulkPoolCfg{
			name:     name
			producer: producer
			consumer: consumer
			nbuf:     nbuf
			bufsz:    bufsz
		}
	}
	pools := [pool('one', 'hot', 'hot_t', 1, 50), pool('window', 'hot', 'cool', 4, 128),
		pool('two', 'hot', 'hot_t', 3, 64), pool('sat', 'cool', 'cool_t', 2, 32)]
	off, bytes := bulk_offsets(pools, pm, '')
	assert off.keys() == ['one', 'two'] // the window's and the satellite's take nothing here
	mut end := i64(0)
	for p in pools.filter(it.name in off) {
		assert off[p.name] == end && end % 64 == 0
		end += bulk_bytes(p.nbuf, p.bufsz)
		end += (64 - end % 64) % 64
	}
	assert end == bytes
	assert bulk_build_flag(pools, pm, '') == ' -d bulk_lines=${bytes / 32}'
	// each image counts its own from 0
	sat, sat_bytes := bulk_offsets(pools, pm, 'cool')
	assert sat == {
		'sat': i64(0)
	}
	assert bulk_build_flag(pools, pm, 'cool') == ' -d bulk_lines=${sat_bytes / 32}'
	// the largest pools the schema takes are counted, not wrapped
	_, large := bulk_offsets([pool('a', 'hot', 'hot_t', 1024, 1048576),
		pool('b', 'hot', 'hot_t', 1024, 1048576)],
		pm, '')
	assert large > i64(2) * 1024 * 1048576
}

// the two sizes loom2v holds a node's pools to are the ones the platform has
fn test_the_arenas_are_the_sizes_loom2v_counts_on() {
	host := os.read_file(os.join_path(@VMODROOT, 'osal/osal_native.c')) or { panic(err) }
	assert host.contains('#define BULK_ARENA_BYTES (${bulk_host_bytes / 1048576}u * 1024u * 1024u)\n')
	bare := os.read_file(os.join_path(@VMODROOT, 'comm/bulk/store_d_freestanding.v')) or {
		panic(err)
	}
	assert bare.contains('$' + "d('bulk_lines', ${bulk_bare_bytes / 32})")
	ends := os.read_file(os.join_path(@VMODROOT, 'comm/bulk/handles.v')) or { panic(err) }
	assert ends.contains('$' + "d('bulk_ends', ${bulk_host_ends})")
}

// each end a service holds has a number of its own, and a board's table is exactly that long
fn test_the_services_ends_are_numbered() {
	pools := [BulkPoolCfg{
		name:     'a'
		prod_svc: 0
		cons_svc: 1
	}, BulkPoolCfg{
		name:     'b'
		prod_svc: -1 // platform code's
		cons_svc: 0
	}, BulkPoolCfg{
		name:     'c'
		prod_svc: 1
		cons_svc: -1
	}]
	assert bulk_end_idx(pools, 'a', true) == 0 && bulk_end_idx(pools, 'a', false) == 1
	assert bulk_end_idx(pools, 'b', false) == 2 && bulk_end_idx(pools, 'c', true) == 3
	assert bulk_end_count(pools) == 4
	pm := xcore_partmap()
	assert bulk_build_flag(pools, pm, '').contains(' -d bulk_ends=4')
	assert !bulk_build_flag(pools, pm, 'cool').contains('bulk_ends'), 'a satellite has no service'
	assert !bulk_build_flag(pools[..0], pm, '').contains('bulk_ends')
}

// the host's arena has a fixed size, and so has its table of the services' ends: a node past either is
// refused rather than run outside it
fn test_a_host_node_past_the_arena_is_refused() {
	tmp := os.join_path(os.temp_dir(), 'bulk_gen_host_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ex := os.join_path(@VMODROOT, 'examples', 'service')
	src := os.read_file(os.join_path(ex, 'ecu.toml')) or { panic(err) }
	size := 'bufsz    = 1024'
	assert src.contains(size)
	bin := sysmodel.tool_binary('loom2v') or { panic(err) }
	out := ['sig.v', 'ports.v', 'gen.v', 'manifest.csv'].map(os.join_path(tmp, it))
	generate := fn [tmp, ex, bin, out] (src string) os.Result {
		ecu := os.join_path(tmp, 'ecu.toml')
		os.write_file(ecu, src) or { panic(err) }
		return os.exec([bin, ecu, os.join_path(ex, 'bus.dbc'), out[0], out[1], out[2], out[3]])
	}
	for nbuf, fits in {
		15: true
		16: false // sixteen of a megabyte, and their header
	} {
		r := generate(src.replace_once(size, 'bufsz    = 1048576').replace_once('nbuf     = 4',
			'nbuf     = ${nbuf}'))
		assert (r.exit_code == 0) == fits, r.output
		assert fits || r.output.contains('the [[bulk]] pools need '), r.output
	}
	for more, fits in {
		15: true
		16: false // two ends each, and the example's own two
	} {
		mut pools := ''
		for i in 0 .. more {
			pools += '[[bulk]]\nname = "more${i}"\nproducer = "log_pack"\nconsumer = "log_check"\nbufsz = 32\nnbuf = 1\n\n'
		}
		r := generate(src.replace_once('[[bulk]]\n', '${pools}[[bulk]]\n'))
		assert (r.exit_code == 0) == fits, r.output
		assert fits || r.output.contains('hold 34 ends of [[bulk]] pools together'), r.output
	}
}

// moving a buffer on the satellite rings the owner, whichever end the satellite holds; the owner's
// functions ring nobody, and a pool within the satellite does not either
fn test_the_satellites_end_rings_the_owner() {
	pm := xcore_partmap()
	body := fn (g string, name string) string {
		return g.all_after('pub fn ${name}(').all_before('\n}\n')
	}
	ring := '\tC.xcore_doorbell_ring()\n\treturn true'
	up := [BulkPoolCfg{
		name:     'up'
		producer: 'cool'
		consumer: 'hot'
		bufsz:    512
		nbuf:     4
	}]
	mut sat := emit_bulk_glue(up, pm, 'cool').join('\n')
	assert body(sat, 'bulk_up_publish').ends_with(ring), sat
	assert !emit_bulk_glue(up, pm, '').join('\n').contains('doorbell')
	down := [BulkPoolCfg{
		...up[0]
		name:     'down'
		producer: 'hot'
		consumer: 'cool'
	}]
	sat = emit_bulk_glue(down, pm, 'cool').join('\n')
	assert body(sat, 'bulk_down_release').ends_with(ring), sat
	// a take that gave a buffer back itself, its length wrong, rings as a release does
	assert body(sat, 'bulk_down_take').contains('!= was {\n\t\tC.xcore_doorbell_ring()\n\t}'), sat
	assert !emit_bulk_glue(down, pm, '').join('\n').contains('doorbell')
	local := [BulkPoolCfg{
		...up[0]
		consumer: 'cool_t'
	}]
	assert !emit_bulk_glue(local, pm, 'cool').join('\n').contains('doorbell')
}

// what the ring wakes: each service once, and the comm thread where the owner's end is platform code
fn test_the_ring_wakes_what_holds_an_end() {
	pool := BulkPoolCfg{
		name:     'a'
		producer: 'cool'
		consumer: 'hot'
		bufsz:    64
		nbuf:     2
		cons_svc: 0
		prod_svc: -1
	}
	mut m := Model{}
	m.target.threadx = true
	m.part = xcore_partmap()
	m.services = [ServiceCfg{
		name: 'Drain'
	}]
	m.bulk = [pool, BulkPoolCfg{
		...pool
		name:     'b'
		producer: 'hot'
		consumer: 'cool'
		cons_svc: -1
		prod_svc: 0
	}]
	one := doorbell_rung_fn(m).join('\n')
	assert one.contains('fn xcore_doorbell_rung() {\n\tC.service_wake(0) // Drain\n}'), one
	m.bulk << BulkPoolCfg{
		...pool
		name:     'c'
		cons_svc: -1
	}
	both := doorbell_rung_fn(m).join('\n')
	assert both.contains('\tC.service_wake(0) // Drain\n\tC.comm_wake()\n}'), both
	assert doorbell_arm_lines(m).len == 1 && doorbell_open_lines(m).len == 1
	m.target.threadx = false
	assert doorbell_rung_fn(m).len == 0 && doorbell_arm_lines(m).len == 0
}
