// loom2v's BULK codegen — static pool allocation and V wrapper APIs for bulk endpoints (docs/bulk-transport.md).
module main

import toml
import tools.ecumodel

struct BulkPoolCfg {
pub mut:
	name     string
	producer string
	consumer string
	bufsz    int
	nbuf     int
	// the service that holds an end (docs/service-threads.md), as its wake cell; -1 = platform code
	prod_svc int = -1
	cons_svc int = -1
	// the eth bus holds the end (docs/someip.md "Blocks from a pool"): its thread, by comm/bulk's TxEnd or RxEnd
	prod_eth bool
	cons_eth bool
	host     bool // the host simulation: every core is a thread of one process
}

// held_by: does service `id` hold an end of this pool?
fn (p BulkPoolCfg) held_by(id int) bool {
	return id >= 0 && (p.prod_svc == id || p.cons_svc == id)
}

// prod_platform, cons_platform: is that end platform code's, reached by the generated bulk_<pool>_ calls?
fn (p BulkPoolCfg) prod_platform() bool {
	return p.prod_svc < 0 && !p.prod_eth
}

fn (p BulkPoolCfg) cons_platform() bool {
	return p.cons_svc < 0 && !p.cons_eth
}

// event_len: the most bytes a block of a pool the eth bus holds an end of carries: a buffer is a multiple
// of 32, so the largest one is a little larger than an event.
fn (p BulkPoolCfg) event_len() int {
	return int_min(p.bufsz, ecumodel.event_max)
}

// limit_line: the producer's end of such a pool, held to what an event carries
fn (p BulkPoolCfg) limit_line(end string) []string {
	return if p.event_len() < p.bufsz { ['\t${end}.limit(${p.event_len()})'] } else { []string{} }
}

fn parse_bulk(doc toml.Doc) []BulkPoolCfg {
	mut pools := []BulkPoolCfg{}
	host := doc.value_opt('target') or { toml.Any('') } == toml.Any('')
	service_threads := ecumodel.toml_arr(doc, 'service').map((it.as_map()['thread'] or { toml.Any('') }).string())
	eth := ecumodel.eth_bus_of(doc)
	for b in ecumodel.toml_arr(doc, 'bulk') {
		bm := b.as_map()
		name := (bm['name'] or { toml.Any('') }).string()
		if name == '' {
			continue
		}
		pools << BulkPoolCfg{
			name:     name
			producer: (bm['producer'] or { toml.Any('') }).string()
			consumer: (bm['consumer'] or { toml.Any('') }).string()
			bufsz:    int((bm['bufsz'] or { toml.Any(0) }).int())
			nbuf:     int((bm['nbuf'] or { toml.Any(0) }).int())
			prod_svc: service_threads.index((bm['producer'] or { toml.Any('') }).string())
			cons_svc: service_threads.index((bm['consumer'] or { toml.Any('') }).string())
			prod_eth: eth != '' && (bm['producer'] or { toml.Any('') }).string() == eth
			cons_eth: eth != '' && (bm['consumer'] or { toml.Any('') }).string() == eth
			host:     host
		}
	}
	return pools
}

// bulk_tx_bytes, bulk_rx_bytes: BULK_TX_BYTES(nbuf, bufsz) and BULK_RX_BYTES(nbuf) of boards/common/bulk.h,
// the part of a pool its producer writes (with the buffers) and the one its consumer writes.
fn bulk_tx_bytes(nbuf int, bufsz int) int {
	return 32 + (((2 * 4 * nbuf) + 31) & ~31) + nbuf * bufsz
}

fn bulk_rx_bytes(nbuf int) int {
	return 32 + (((4 * nbuf) + 31) & ~31)
}

// bulk_bytes: the whole pool, one part after the other
fn bulk_bytes(nbuf int, bufsz int) int {
	return bulk_tx_bytes(nbuf, bufsz) + bulk_rx_bytes(nbuf)
}

// bulk_ep_part resolves a [[bulk]] producer/consumer endpoint (a partition OR a thread name)
// to its owning partition. THREAD-first, matching ecumodel.validate_bulk (`thread_part[ep] or
// {ep}`): if a name were ever both a thread and a partition, both sites must classify it the
// same way, or validation and codegen could disagree on cross- vs intra-core.
fn bulk_ep_part(ep string, part PartMap) string {
	return part.thread_part[ep] or { ep }
}

// bulk_ep_core resolves an endpoint to its core, so a pool whose two ends sit on different
// cores is a CROSS-CORE pool.
fn bulk_ep_core(ep string, part PartMap) int {
	return part.core_of[bulk_ep_part(ep, part)] or { 0 }
}

// bulk_cross_core: producer and consumer are on different cores -> the pool must live in the
// shared window (both images address the same bytes), not a per-image global. On the host both are
// threads of one process, and the eth bus's thread is in the image of the service at the other end.
fn bulk_cross_core(p BulkPoolCfg, part PartMap) bool {
	return !p.host && !p.prod_eth && !p.cons_eth && bulk_ep_core(p.producer, part) != bulk_ep_core(p.consumer, part)
}

// bulk_part_local: this partition's code is emitted by the OWNER image — i.e. it is NOT a
// generated satellite (image =) and NOT a hand-written external partition.
fn bulk_part_local(ptn string, part PartMap) bool {
	return ptn !in part.image && !(part.external[ptn] or { false })
}

// bulk_in_image: does the image identified by `image_part` ('' = owner) emit this pool? The
// rule is uniform for intra- and cross-core pools: an image emits a pool iff one of the pool's
// endpoints lives in THAT image. So an intra-core pool sitting inside a satellite partition is
// emitted by the satellite (where its FBs run), NOT dumped into the owner's BSS; and a satellite
// only emits the shared pools it is actually an endpoint of.
fn bulk_in_image(p BulkPoolCfg, part PartMap, image_part string) bool {
	pp := bulk_ep_part(p.producer, part)
	cp := bulk_ep_part(p.consumer, part)
	if image_part != '' {
		return pp == image_part || cp == image_part
	}
	return bulk_part_local(pp, part) || bulk_part_local(cp, part)
}

// bulk_image_role reports whether the image `image_part` ('' = owner) is the PRODUCER and/or the
// CONSUMER end of any CROSS-core pool, an end held by a [[service]] left out. A platform service loop on that image polls the pool
// accordingly (docs/bulk-transport.md "service threads for everything else"); the app never
// touches that end. Intra-core pools terminate within one image and need no cross-core service.
fn bulk_image_role(bulk []BulkPoolCfg, part PartMap, image_part string) (bool, bool) {
	mut produces := false
	mut consumes := false
	for p in bulk {
		if !bulk_cross_core(p, part) {
			continue
		}
		pp := bulk_ep_part(p.producer, part)
		cp := bulk_ep_part(p.consumer, part)
		here := fn (ptn string, part PartMap, image_part string) bool {
			return if image_part == '' { bulk_part_local(ptn, part) } else { ptn == image_part }
		}
		if p.prod_svc < 0 && here(pp, part, image_part) {
			produces = true
		}
		if p.cons_svc < 0 && here(cp, part, image_part) {
			consumes = true
		}
	}
	return produces, consumes
}

// emit_bulk_service_decls externs the platform bulk-service seams this image needs. The glue C
// implements them: the producer service loans a buffer,
// fills it, and publishes; the consumer service polls valid/take, uses the buffer, and releases.
// The app sees a pool only where a [[service]] holds the end, and then as comm.bulk's Tx or Rx.
fn emit_bulk_service_decls(bulk []BulkPoolCfg, part PartMap, image_part string) []string {
	produces, consumes := bulk_image_role(bulk, part, image_part)
	mut out := []string{}
	if produces {
		out << 'fn C.xcore_bulk_produce() // platform producer service (glue): loan+fill+publish'
	}
	if consumes {
		out << 'fn C.xcore_bulk_consume() // platform consumer service (glue): poll+take+release'
	}
	return out
}

// emit_bulk_service_arm emits the per-loop service poll(s) for this image, `indent`-prefixed.
// A poll each pass; on the owner the satellite's doorbell also starts a pass (doorbell_rung_fn).
fn emit_bulk_service_arm(bulk []BulkPoolCfg, part PartMap, image_part string, indent string) []string {
	produces, consumes := bulk_image_role(bulk, part, image_part)
	mut out := []string{}
	if produces {
		out << '${indent}C.xcore_bulk_produce() // cross-core bulk producer (platform-owned pool)'
	}
	if consumes {
		out << '${indent}C.xcore_bulk_consume() // cross-core bulk consumer (platform-owned pool)'
	}
	return out
}

// the arena's size where the node's pools do not set it: osal_native.c's BULK_ARENA_BYTES, and the
// default of comm/bulk's store_d_freestanding.v, which a bare-metal Makefile gets (both pinned equal
// by gen_bulk_test.v). A ThreadX image's is exactly what its pools need (bulk_build_flag).
const bulk_host_bytes = 16 * 1024 * 1024
const bulk_bare_bytes = 8192

// bulk_offsets: where each pool of the image `image_part` ('' = owner) starts in the platform's arena
// (comm/bulk), and how many bytes they take together. 64 apart, a cache line of the host, so that no
// two pools share one. A cross-core pool is in the shared window and takes none.
fn bulk_offsets(pools []BulkPoolCfg, part PartMap, image_part string) (map[string]i64, i64) {
	mut off := map[string]i64{}
	mut next := i64(0)
	for p in pools {
		if bulk_in_image(p, part, image_part) && !bulk_cross_core(p, part) {
			off[p.name] = next
			next += (i64(bulk_bytes(p.nbuf, p.bufsz)) + 63) / 64 * 64
		}
	}
	return off, next
}

// bulk_host_ends: how many pool ends the services of a PC node may hold, the default of comm/bulk's
// handles.v (pinned equal by gen_bulk_test.v). A ThreadX image has as many as it needs (bulk_build_flag).
const bulk_host_ends = 32

// bulk_end_count: the pool ends services hold
fn bulk_end_count(pools []BulkPoolCfg) int {
	return pools.filter(it.prod_svc >= 0).len + pools.filter(it.cons_svc >= 0).len
}

// bulk_end_idx: which of them is this pool's, the producer's or the consumer's
fn bulk_end_idx(pools []BulkPoolCfg, name string, producer bool) int {
	mut i := 0
	for p in pools {
		if p.prod_svc >= 0 {
			if p.name == name && producer {
				return i
			}
			i++
		}
		if p.cons_svc >= 0 {
			if p.name == name && !producer {
				return i
			}
			i++
		}
	}
	return -1
}

// validate_bulk_arena: the node's pools fit the storage its platform has for them, and its services' ends
// the table of them. A ThreadX image's are made to fit, and its linker says when the RAM does not.
fn validate_bulk_arena(m Model) {
	_, bytes := bulk_offsets(m.bulk, m.part, '')
	ends := bulk_end_count(m.bulk)
	if !m.target.on && ends > bulk_host_ends {
		panic('loom2v: the [[service]]s hold ${ends} ends of [[bulk]] pools together, and a PC node has room for ${bulk_host_ends}')
	}
	room := if m.target.threadx {
		return
	} else if m.target.on {
		bulk_bare_bytes
	} else {
		bulk_host_bytes
	}
	if bytes > room {
		panic('loom2v: the [[bulk]] pools need ${bytes} bytes together, and this target holds ${room} — lower an `nbuf` or a `bufsz`')
	}
}

// bulk_build_flag: the arena's size, in the 32-byte lines it is made of, and how many ends the image's
// services hold, for the LOOM_VDEFS of its gen/loom_build.mk
fn bulk_build_flag(pools []BulkPoolCfg, part PartMap, image_part string) string {
	_, bytes := bulk_offsets(pools, part, image_part)
	mut flags := if bytes > 0 { ' -d bulk_lines=${bytes / 32}' } else { '' }
	if image_part == '' && bulk_end_count(pools) > 0 { // services are the owner image's
		flags += ' -d bulk_ends=${bulk_end_count(pools)}'
	}
	return flags
}

// bulk_import: the import an image's bulk glue needs — none when it emits no pool
fn bulk_import(pools []BulkPoolCfg, part PartMap, image_part string) []string {
	if pools.any(bulk_in_image(it, part, image_part)) {
		return ['import comm.bulk // the pool API over boards/common/bulk.h']
	}
	return []string{}
}

// XPool is where a cross-core pool lies: its producer's part and its consumer's (REQ-BULK-005), each at
// this offset into the half of the shared window that the core of that side writes.
struct XPool {
	tx     int
	rx     int
	tx_own bool // the owner's half holds the producer's part, and the satellite's the consumer's; else the other way round
}

// bulk_xcore_places: every cross-core pool of the node in declaration order, 32 B-aligned in each half,
// whichever image is emitted: so the owner and a satellite address the same bytes.
fn bulk_xcore_places(pools []BulkPoolCfg, part PartMap) map[string]XPool {
	mut at := map[string]XPool{}
	mut own, mut sat := 0, 0
	for p in pools {
		if !bulk_cross_core(p, part) {
			continue
		}
		tx := (bulk_tx_bytes(p.nbuf, p.bufsz) + 31) & ~31
		rx := bulk_rx_bytes(p.nbuf)
		if bulk_part_local(bulk_ep_part(p.producer, part), part) {
			at[p.name] = XPool{own, sat, true}
			own += tx
			sat += rx
		} else {
			at[p.name] = XPool{sat, own, false}
			sat += tx
			own += rx
		}
	}
	for half, bytes in {
		'the owner':     own
		'the satellite': sat
	} {
		if bytes > xcore_bulk_max {
			panic('loom2v: cross-core [[bulk]] pools need ${bytes} B of the shared memory that ${half} writes, and ' +
				'there are ${xcore_bulk_max} B of it for pools (XCORE_BULK_MAX, boards/common/xcore_map.h) — lower an `nbuf` or a `bufsz`')
		}
	}
	return at
}

// emit_bulk_glue generates V declarations and wrapper functions for bulk pools. An INTRA-core
// pool gets a place in the arena the platform owns (bulk_offsets), so no partition's code holds its memory;
// a CROSS-CORE pool (producer/consumer on different cores) is placed at fixed addresses in the board's
// shared window (bulk_xcore_places), so both images address the SAME pool without exchanging state.
//
// image_part selects WHICH image this is emitting for: '' = the bus OWNER (emits pools whose
// endpoints are its local partitions — intra-core ones in its arena, plus the shared window pools
// it is an endpoint of); a satellite partition name = that SATELLITE image (emits the pools it
// is an endpoint of, using the SAME globally-computed offsets so both images derive an identical
// pointer for any shared pool).
fn emit_bulk_glue(pools []BulkPoolCfg, part PartMap, image_part string) []string {
	if pools.len == 0 {
		return []string{}
	}
	places := bulk_xcore_places(pools, part)
	// Each image emits the pools it owns an endpoint of (owner = its local partitions; a
	// satellite = itself). This keeps an intra-core satellite-local pool in the satellite.
	scoped := pools.filter(bulk_in_image(it, part, image_part))
	if scoped.len == 0 {
		return []string{}
	}
	local_off, _ := bulk_offsets(pools, part, image_part)
	mut g := []string{}
	g << ''
	g << '// --- Bulk Transport Pools (docs/bulk-transport.md) ---'
	// the pool API is comm.bulk's (bulk_import): bulk.h is a C include, and in this module it would
	// stop V3 declaring every other C function the image calls
	if scoped.any(it.name in places) {
		// where the two halves start is a PLATFORM seam (boards/common/xcore_owner.c, xcore_sat.c):
		// generated code includes no board header
		g << 'fn C.xcore_bulk_own(u32) voidptr // what the owner writes of the shared pools, at this offset'
		g << 'fn C.xcore_bulk_sat(u32) voidptr // and what the satellite writes'
	}
	if image_part != '' && scoped.any(bulk_rings(it, part)) {
		g << "fn C.xcore_doorbell_ring() // interrupt the owner, whose end of the pool waits (the board's doorbell)"
	}
	g << ''

	for p in scoped {
		cross := p.name in places
		place := if cross { 'the shared window' } else { "the platform's arena" }
		g << '// --- Bulk pool: ${p.name} (${p.nbuf} x ${p.bufsz} B; ${p.producer} -> ${p.consumer}; ${place}) ---'
		if cross {
			// no per-image global — the pool IS the shared window bytes; both images derive the
			// SAME addresses. One side (the producer image) calls _init; the other polls _valid()
			// before first use (bulk.h attach handshake).
			at := places[p.name]
			tx, rx := if at.tx_own { 'own', 'sat' } else { 'sat', 'own' }
			g << 'fn bulk_${p.name}_ptr() C.bulk_t {'
			g << '\treturn bulk.parts(C.xcore_bulk_${tx}(${at.tx}), C.xcore_bulk_${rx}(${at.rx}))'
			g << '}'
		} else {
			g << 'fn bulk_${p.name}_ptr() C.bulk_t {'
			g << '\treturn bulk.at(${local_off[p.name]}, u32(${p.nbuf}), u32(${p.bufsz})) // ${bulk_bytes(p.nbuf, p.bufsz)} bytes of comm/bulk'
			g << '}'
		}
		g << ''
		// Capability split: emit only the ROLE-appropriate wrappers for this image. The producer
		// owns bring-up + the free/publish side (init/loan/publish/overflows); the consumer owns
		// the take/release side (valid/ready/take/release). Calling the wrong side from the wrong
		// image would corrupt the other side's ring cursors — so for a CROSS-core pool the wrong
		// half simply doesn't exist here. An INTRA-core pool has both ends in one image, so it
		// emits the full API. `buf` is shared (producer fills, consumer reads).
		pp := bulk_ep_part(p.producer, part)
		cp := bulk_ep_part(p.consumer, part)
		prod_here := if image_part == '' { bulk_part_local(pp, part) } else { pp == image_part }
		cons_here := if image_part == '' { bulk_part_local(cp, part) } else { cp == image_part }
		// an end a service holds is its own (bulk_attach_lines), and no function here moves it; one of
		// platform code wakes the service at the other end, when that runs in this image
		if prod_here && p.prod_platform() {
			g << 'pub fn bulk_${p.name}_init() {'
			g << '\tbulk.init(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}))'
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_loan() int {'
			g << '\treturn bulk.loan(bulk_${p.name}_ptr(), u32(${p.nbuf}))'
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_publish(idx int, len u32) bool {'
			g << '\tif idx < 0 || idx >= ${p.nbuf} || len > u32(${p.bufsz}) {'
			g << '\t\treturn false'
			g << '\t}'
			g << '\tbulk.publish(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(idx), len)'
			if p.cons_svc >= 0 && image_part == '' {
				g << '\t${service_wake_call(p.host, p.cons_svc)}'
			} else if image_part != '' && bulk_rings(p, part) {
				g << '\tC.xcore_doorbell_ring()'
			}
			g << '\treturn true'
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_overflows() u32 {'
			g << '\treturn bulk.overflows(bulk_${p.name}_ptr())'
			g << '}'
			g << ''
		}
		if cons_here && p.cons_platform() {
			g << 'pub fn bulk_${p.name}_valid() bool {'
			g << '\treturn bulk.valid(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}))'
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_ready() u32 {'
			g << '\treturn bulk.ready(bulk_${p.name}_ptr(), u32(${p.nbuf}))'
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_take(len &u32) int {'
			take := 'bulk.take(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}), len)'
			back := if p.prod_svc >= 0 && image_part == '' {
				service_wake_call(p.host, p.prod_svc)
			} else if image_part != '' && bulk_rings(p, part) {
				'C.xcore_doorbell_ring()'
			} else {
				''
			}
			if back != '' {
				// one refused for its length goes back to the pool: the producer may wait for it
				g << '\twas := bulk.released(bulk_${p.name}_ptr())'
				g << '\tidx := ${take}'
				g << '\tif bulk.released(bulk_${p.name}_ptr()) != was {'
				g << '\t\t${back}'
				g << '\t}'
				g << '\treturn idx'
			} else {
				g << '\treturn ${take}'
			}
			g << '}'
			g << ''
			g << 'pub fn bulk_${p.name}_release(idx int) bool {'
			g << '\tif idx < 0 || idx >= ${p.nbuf} {'
			g << '\t\treturn false'
			g << '\t}'
			g << '\tbulk.release(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(idx))'
			if p.prod_svc >= 0 && image_part == '' {
				g << '\t${service_wake_call(p.host, p.prod_svc)}'
			} else if image_part != '' && bulk_rings(p, part) {
				g << '\tC.xcore_doorbell_ring()'
			}
			g << '\treturn true'
			g << '}'
			g << ''
		}
		if !(prod_here && p.prod_platform()) && !(cons_here && p.cons_platform()) {
			continue // no platform end here: nobody to hand a buffer's address to
		}
		g << '// entries of either end that named no buffer, or more bytes than one holds: passed over'
		g << 'pub fn bulk_${p.name}_rejected() u32 {'
		g << '\treturn bulk.rejected(bulk_${p.name}_ptr())'
		g << '}'
		g << ''
		g << 'pub fn bulk_${p.name}_buf(idx int) &u8 {'
		g << '\tif idx < 0 || idx >= ${p.nbuf} {'
		g << '\t\treturn unsafe { nil }'
		g << '\t}'
		g << '\treturn bulk.buf(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}), u32(idx))'
		g << '}'
		g << ''
	}
	return g
}

// bulk_boot_lines: before the owner releases its satellite, no shared pool of an earlier boot is left
// to take from: the owner takes back those it fills, and takes nothing of those the satellite filled.
// Whichever side produces sets the pool up again.
fn bulk_boot_lines(m Model) []string {
	places := bulk_xcore_places(m.bulk, m.part)
	return m.bulk.filter(bulk_cross_core(it, m.part)
		&& bulk_in_image(it, m.part, '')).map('\tbulk.${if places[it.name].tx_own { 'retract' } else { 'forget' }}(bulk_${it.name}_ptr()) // the window outlives a reset')
}

// --- the doorbell between the cores (boards/common/xcore_api.h) ---------------------------------

// bulk_rings: does moving a buffer of this pool on a satellite interrupt the owner? Every pool the two
// share: at the owner's end waits a service, or the comm thread. The other way there is nothing to
// wake: a satellite's end is its platform code's, which runs each pass.
fn bulk_rings(p BulkPoolCfg, part PartMap) bool {
	return bulk_cross_core(p, part) && bulk_in_image(p, part, '')
}

fn doorbell_on(m Model) bool {
	return (m.target.threadx && m.bulk.any(bulk_rings(it, m.part))) || doorbell_raw(m)
}

// doorbell_decls: the owner's half
fn doorbell_decls(m Model) []string {
	if !doorbell_on(m) {
		return []string{}
	}
	return ["fn C.xcore_doorbell_open() // the board's doorbell between the cores: it can be rung",
		'fn C.xcore_doorbell_arm() // a ring interrupts this core']
}

// doorbell_open_lines: before the satellite is released, which may ring at once
fn doorbell_open_lines(m Model) []string {
	return if doorbell_on(m) { ['\tC.xcore_doorbell_open()'] } else { []string{} }
}

// doorbell_arm_lines: with the kernel up and the services' wake cells there. The comm thread's is made
// later; until then comm_wake does nothing and that thread has not begun to wait.
fn doorbell_arm_lines(m Model) []string {
	return if doorbell_on(m) { ['\tC.xcore_doorbell_arm()'] } else { []string{} }
}

// doorbell_rung_fn: what the board's interrupt handler calls. The ring does not say what moved,
// so everything that holds an end here is woken: one whose pool did not looks once and waits again.
fn doorbell_rung_fn(m Model) []string {
	if !doorbell_on(m) {
		return []string{}
	}
	mut cells := []int{}
	mut names := []string{}
	mut comm := doorbell_raw(m) // its frames wait for the comm thread (gen_satcomm.v)
	for p in m.bulk.filter(bulk_rings(it, m.part)) {
		id := if bulk_part_local(bulk_ep_part(p.producer, m.part), m.part) {
			p.prod_svc
		} else {
			p.cons_svc
		}
		if id < 0 {
			comm = true
		} else if id !in cells {
			cells << id
			names << m.services[id].name
		}
	}
	mut g := []string{}
	if comm {
		g << ['', "fn C.comm_wake() // the comm thread, which runs the platform's end"]
	}
	g << ['', '// xcore_doorbell_rung: the other core moved ' + if m.bulk.any(bulk_rings(it, m.part)) { 'a buffer of a pool the two share' } else { 'a frame here' } + ' (interrupt context)',
		"@[export: 'xcore_doorbell_rung']", 'fn xcore_doorbell_rung() {']
	for i, id in cells {
		g << '\tC.service_wake(${id}) // ${names[i]}'
	}
	if comm {
		g << '\tC.comm_wake()'
	}
	g << '}'
	return g
}

// --- ends held by a service --------------------------------------------------------------------

fn service_wake_call(host bool, id int) string {
	return if host { 'osal.service_wake(${id})' } else { 'C.service_wake(${id})' }
}

// service_pools: the pools one end of which `unit` holds, none for an FB
fn service_pools(m Model, unit string) []BulkPoolCfg {
	id := service_idx(m, unit)
	return m.bulk.filter(it.held_by(id))
}

// bulk_port_lines: a service's pool ends (module ports), the third argument of its on_wake
fn bulk_port_lines(m Model, unit string) []string {
	pools := service_pools(m, unit)
	if pools.len == 0 {
		return []string{}
	}
	id := service_idx(m, unit)
	mut out := ['pub struct ${unit}Pools {', 'pub mut:']
	for p in pools {
		typ, peer := if p.prod_svc == id {
			'Tx', '-> ${p.consumer}'
		} else {
			'Rx', '<- ${p.producer}'
		}
		out << '\t// pool "${p.name}" — ${p.nbuf} buffers of ${p.bufsz} bytes, ${peer}'
		out << '\t${snake(p.name)} bulk.${typ}'
	}
	out << '}'
	return out
}

// bulk_ports_import: for the port structs that hold ends
fn bulk_ports_import(m Model) []string {
	return if m.bulk.any(it.prod_svc >= 0 || it.cons_svc >= 0) {
		['import comm.bulk // the ends of the pools a service holds']
	} else {
		[]string{}
	}
}

// pool_end: a service's end of a pool in the state of its thread, which runs no other
fn pool_end(p BulkPoolCfg) string {
	return 'end_${snake(p.name)}'
}

// bulk_state_fields: the ends live in the state of the service's thread
fn bulk_state_fields(m Model, unit string) []string {
	id := service_idx(m, unit)
	return service_pools(m, unit).map('\t${pool_end(it)} bulk.${if it.prod_svc == id { 'TxEnd' } else { 'RxEnd' }} // the end of pool "${it.name}" that ${unit} holds')
}

// bulk_app_fields: what the service itself has of them, in its thread's application memory
fn bulk_app_fields(m Model, units []string) []string {
	return units.filter(service_pools(m, it).len > 0).map('\tpools_${snake(it)} ports.${it}Pools // which pool ends it holds')
}

// bulk_begin_lines: before each run, so that what moves during it is news afterwards
fn bulk_begin_lines(m Model, unit string) []string {
	return service_pools(m, unit).map('\tst.${pool_end(it)}.begin()')
}

// bulk_attach_lines: at the entry of the service's thread. The producer sets its pool up; a consumer
// that starts first finds it not valid yet, and is woken by the first buffer. The service gets the number
// of its end last, once the end says what it does.
fn bulk_attach_lines(m Model, unit string, own string) []string {
	id := service_idx(m, unit)
	mut g := []string{}
	for p in service_pools(m, unit) {
		at := 'st.${pool_end(p)}'
		peer := if p.prod_svc == id { p.cons_svc } else { p.prod_svc }
		wake := if peer < 0 { 'unsafe { nil }, 0' } else { 'bulk_wake, ${peer}' }
		if p.prod_svc == id {
			g << '\tbulk.init(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}))'
			g << '\t${at}.attach(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}), ${wake})'
			if p.cons_eth {
				g << p.limit_line(at)
			}
		} else {
			g << '\t${at}.attach(bulk_${p.name}_ptr(), u32(${p.nbuf}), u32(${p.bufsz}), ${wake})'
		}
		g << '\tg_appmem_${own}.pools_${snake(unit)}.${snake(p.name)} = g_st_${own}.${pool_end(p)}.open(${bulk_end_idx(m.bulk, p.name, p.prod_svc == id)})'
	}
	return g
}

// bulk_wake_fn: what an end calls when it has moved a buffer
fn bulk_wake_fn(m Model) []string {
	if !m.bulk.any((it.prod_svc >= 0 || it.prod_eth) && (it.cons_svc >= 0 || it.cons_eth)) {
		return []string{}
	}
	call := if m.target.on { 'C.service_wake(id)' } else { 'osal.service_wake(id)' }
	return ['', '// bulk_wake: a pool end has moved a buffer: runs the service at the other end',
		'fn bulk_wake(id int) {', '\t${call}', '}']
}
