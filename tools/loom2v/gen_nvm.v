// loom2v's persistence codegen (docs/nvm.md P2, "the toml part"): a signal with
// `persist = "now" | "shutdown"` is restored before the application's first
// activation and journaled by the platform afterwards — the FB cannot tell.
//
//   [nvm]
//   min_write_ms   = 1000   # the ONE system write floor ("now" pacing)
//   sector_records = 4096   # journal geometry, for the generation-time checks
//   endurance      = 10000  # flash erase cycles (wear math)
//   min_years      = 10     # required wear lifetime at worst-case write rates
//   [nvm.assume]            # the VEHICLE's rates, per day (gen_wear.v; conservative defaults)
//   cycles_per_day = 144    # operation cycles; resets/clears/setting changes/codings per day too
//
// What the generator owns (nothing of this exists at runtime as config):
//   - SCHEMA IDENTITY: each persistent signal's block id = a 16-bit FNV hash of
//     name + field names + types (insert/reorder/rename safe; any layout change
//     = new identity = declared default). Collisions fail generation with an
//     `nvm_id = N` pin suggestion.
//   - the WEAR CHECK (REQ-NVM-010, gen_wear.v): every journal writer — these
//     signals, the clean markers, the fault memory, the parameters, the 0x27
//     failed-key state — in one
//     worst-case records/hour against sector geometry + endurance; a config
//     that cannot survive `min_years` fails generation naming each share.
//   - the emitted wiring: journal mount + prune + restore staging BEFORE the
//     kernel starts (single-threaded window), per-thread cell restore, wrapper
//     staging through intra-core IOC cells (single-writer, wait-free, proven),
//     and the comm-thread service (change+floor-gated puts; the NM
//     prepare-bus-sleep edge flushes everything, marks clean, and runs the
//     deferred erase in the quiet window).
//
// P2 cut: persistent signals are LOCAL (written and read on one thread) with
// 1..2 unsigned fields (<= 8 packed bytes — they stage through one ioc cell).
// A satellite FB's (REQ-PLACE-006) stages through its up channel instead, and its
// restore goes down a channel before the satellite is released (nvm_read_lines,
// nvm_sat_restore_lines).
// Wider/chained persistent signals arrive with a cell that carries them; the JOURNAL
// already handles chains (platform blocks use them today).
module main

import toml
import comm.fault
import comm.uds
import nvm
import tools.ecumodel

struct NvmCfg {
mut:
	on             bool
	min_write_ms   u32 = 1000
	sector_records u32 = 4096
	endurance      u32 = 10000
	min_years      u32 = 10
	assume         WearAssume // [nvm.assume]: the vehicle's rates the wear check takes
}

const nvm_keys = ['enabled', 'min_write_ms', 'sector_records', 'endurance', 'min_years', 'assume']

fn parse_nvm(doc toml.Doc) NvmCfg {
	mut t := NvmCfg{}
	ncfg := doc.value_opt('nvm') or { return t }
	nm := ncfg.as_map()
	for k, _ in nm {
		if k !in nvm_keys {
			panic('loom2v: [nvm] unknown key "${k}" (allowed: ${nvm_keys})')
		}
	}
	t.assume = parse_wear_assume(nm)
	if nm.len == 1 && 'assume' in nm {
		return t // [nvm.assume] alone states the vehicle's rates; it declares no storage
	}
	t.on = (nm['enabled'] or { toml.Any(true) }).bool()
	t.min_write_ms = nvm_range(nm, 'min_write_ms')
	t.sector_records = nvm_range(nm, 'sector_records')
	t.endurance = nvm_range(nm, 'endurance')
	t.min_years = nvm_range(nm, 'min_years')
	return t
}

// nvm_range: a bounded positive [nvm] integer — a negative typo must fail
// generation, not wrap through a u32 cast into "never writes for 49 days".
// (its default and bounds are the schema's: tools/cfgschema)
fn nvm_range(nm map[string]toml.Any, key string) u32 {
	return u32(schema_int(nm, 'nvm', key, schema_key('nvm', key).default_int(), '[nvm]'))
}

// field_width: packed bytes of one signal field (persist supports unsigned scalars).
fn field_width(typ string) int {
	return match typ {
		'u8' { 1 }
		'u16' { 2 }
		'u32' { 4 }
		else { 0 }
	}
}

fn (si SigInfo) packed_size() int {
	mut n := 0
	for f in si.fields {
		n += field_width(f.typ)
	}
	return n
}

// nvm_hash16: FNV-1a over the schema identity string, folded to 16 bits and
// kept off the reserved values (0 = marker, 0xFFFF = erased-like).
fn nvm_hash16(ident string) u16 {
	mut h := u32(0x811C_9DC5)
	for b in ident.bytes() {
		h ^= u32(b)
		h *= 16777619
	}
	mut id := u16((h & 0xFFFF) ^ (h >> 16))
	if id == 0 || id == 0xFFFF {
		id = 1
	}
	return id
}

// derive_nvm validates every persistent signal and assigns identities. Returns
// (ordered names, name -> id). Panics with actionable messages — all of this
// is generation-time (REQ-NVM-010: wear provable at configuration time).
fn derive_nvm(mut m Model, doc toml.Doc) ([]string, map[string]u16) {
	mut names := []string{}
	mut ids := map[string]u16{}
	if !m.target.threadx {
		// warn-off BEFORE any validation can panic: a host config with a
		// persist key gets the standard module warning, not a hard failure
		for sname in m.sig_names {
			if (m.sig_of[sname] or { continue }).persist != '' {
				eprintln('loom2v: WARNING: [nvm] persistence is generated for the ThreadX ' +
					'comm-thread target only. Building WITHOUT persistence.')
				break
			}
		}
		return names, ids
	}
	for sname in m.sig_names {
		si := m.sig_of[sname] or { continue }
		if si.persist == '' {
			continue
		}
		if si.persist !in ['now', 'shutdown'] {
			panic('loom2v: signal "${sname}" persist = "${si.persist}" — the policy is ' +
				'"now" (floored write-through) or "shutdown" (sleep-flush only), an INTENT, ' +
				'not a tuning number (docs/nvm.md)')
		}
		if !m.nvm.on {
			panic('loom2v: signal "${sname}" is persistent but there is no [nvm] block — ' +
				'declare the storage (min_write_ms, sector geometry) first')
		}
		if !si.local {
			panic('loom2v: persistent signal "${sname}" is not thread-local (from "${si.from}" ' +
				'to "${si.to}") — P2 persists local signals; bus/cross-core persistence is not designed')
		}
		wp := ep_part(m.part, si.from)
		if (m.part.external[wp] or { false }) && (m.part.image[wp] or { '' }) == '' {
			panic('loom2v: persistent signal "${sname}" is local to partition "${wp}", a ' +
				'hand-written satellite (external = true) — the owner journal serves a generated ' +
				'satellite (image =) only, through the channels it generates for both images')
		}
		if (m.xdown_persist[sname] or { false }) && (m.fb_reads_owner[sname] or { 0 }) > 0 {
			panic('loom2v: persistent signal "${sname}" is written on satellite partition "${wp}" ' +
				'and read by an owner FB — the journal service reads its up channel, and an owner FB ' +
				'reading it as well is not generated; write a second signal for the owner reader')
		}
		if !m.nm.on {
			panic('loom2v: persistent signals need [nm] — the NM prepare-bus-sleep edge IS the ' +
				'generated flush/mark-clean/erase quiet point (docs/nvm.md shutdown choreography); ' +
				'without it values would never flush and every boot would read unclean')
		}
		if si.has_status || si.fields.any(it.name == 'valid') {
			panic('loom2v: persistent signal "${sname}" has a status / `valid` field — persistence ' +
				'restores VALUES; freshness is not a stored property')
		}
		if si.fields.len < 1 || si.fields.len > 2 {
			panic('loom2v: persistent signal "${sname}" has ${si.fields.len} fields — the P2 ' +
				'staging cell carries 1..2 unsigned fields (split the signal, or wait for the ' +
				'wide-persist phase)')
		}
		for f in si.fields {
			if field_width(f.typ) == 0 {
				panic('loom2v: persistent signal "${sname}" field "${f.name}" is ${f.typ} — ' +
					'persist supports unsigned scalar fields (u8/u16/u32)')
			}
		}
		// PIN CAVEAT: a pinned id keeps its identity ACROSS layout changes —
		// the runtime guard is only the packed-length check, so an equal-size
		// field change (u32 -> u16+u16) reinterprets old bytes silently. Pin
		// ONLY to resolve hash collisions, and BUMP THE PIN when editing the
		// fields (the hash path invalidates automatically; pins are manual).
		if si.nvm_id == 0xFFFF {
			panic('loom2v: signal "${sname}" pins nvm_id = 65535 — 0xFFFF is reserved ' +
				'(erased-like) and 0 is the clean marker; pin within 1..65534')
		}
		id := if si.nvm_id != 0 {
			si.nvm_id
		} else {
			// RESIDUAL (16-bit identity space): a RETIRED signal's flash
			// records keep their id until pruned+compacted; a NEW signal
			// whose hash collides with a retired id AND matches its packed
			// size restores stale bytes ONCE (until first overwrite). The
			// collision check below covers CURRENT signals only — historic
			// ids are unknowable. Odds ~n_retired/65k per new signal; a
			// 32-bit identity (record format vNext) removes it.
			// COUPLING INVARIANT: the hash derives from si.fields in the SAME
			// order the pack/unpack/restore emitters use — identity and byte
			// layout can only ever drift TOGETHER (new identity -> declared
			// default: safe loss), never apart (which would silently
			// reinterpret old bytes). Never hash a differently-ordered view.
			nvm_hash16('${sname}:${si.fields.map('${it.name}=${it.typ}').join(',')}')
		}
		for other, oid in ids {
			if oid == id {
				panic('loom2v: persistent signals "${other}" and "${sname}" collide on nvm id ' +
					'0x${id.hex()} — pin one explicitly with `nvm_id = <1..65534>`')
			}
		}
		ids[sname] = id
		names << sname
	}
	if names.len == 0 {
		return names, ids
	}
	// the journal's RAM pool holds max_blocks distinct ids — and stale ids
	// from OLDER firmware occupy rows until prune() runs, so leave migration
	// headroom rather than filling the pool with current ids.
	if names.len > 48 {
		panic('loom2v: ${names.len} persistent signals exceed the safe pool budget ' +
			'(journal pool = 64 rows, and schema migrations need headroom for stale ' +
			'ids until prune) — persist less, or grow nvm.max_blocks first')
	}
	// capacity: the docs/nvm.md headroom rule, enforced at generation — the
	// worst-case sleep-edge flush (EVERY signal dirty + the clean marker) must
	// fit in the post-compact free space, so the flush NEVER needs an erase:
	// sector >= live set (n + marker) + flush set (n + marker) = 2n + 2.
	live := u32(names.len) + 1
	if live + live > m.nvm.sector_records {
		panic('loom2v: ${names.len} persistent signals need ${live + live} records of ' +
			'sector headroom (live set + a full sleep-edge flush, docs/nvm.md) but ' +
			'[nvm] sector_records = ${m.nvm.sector_records} — grow the sectors or persist less')
	}
	// every persistent signal has exactly one writer that reads it (the staging cell is SPSC
	// regardless of policy); its period is the wear check's input (check_journal_wear)
	for sname in names {
		writer_period_ms(doc, sname)
	}
	return names, ids
}

// writer_period_ms: the activation period of THE handler that writes a
// persistent signal. Exactly one writer is required — the staging cell is
// single-writer (SPSC) and the wear check needs one honest rate.
fn writer_period_ms(doc toml.Doc, sname string) u32 {
	mut period := u32(0)
	mut writers := 0
	mut writer_reads := false
	for fb in ecumodel.app_units(doc) {
		for h in (fb.as_map()['handler'] or { toml.Any([]toml.Any{}) }).array() {
			hm := h.as_map()
			for w in (hm['writes'] or { toml.Any([]toml.Any{}) }).array() {
				if w.string() == sname {
					writers++
					period = u32((hm['period_ms'] or { toml.Any(0) }).int())
					for r in (hm['reads'] or { toml.Any([]toml.Any{}) }).array() {
						if r.string() == sname {
							writer_reads = true
						}
					}
				}
			}
		}
	}
	if writers > 1 {
		panic('loom2v: persistent signal "${sname}" has ${writers} writers — the staging ' +
			'cell is single-writer and the wear check needs one rate; keep one writing handler')
	}
	if writers == 1 && !writer_reads {
		panic('loom2v: persistent signal "${sname}"\'s writing handler does not READ it — ' +
			'the first dispatch would clobber the restored value with freshly computed state, ' +
			'defeating persistence. A value that must survive resets should be derivable from ' +
			'itself: add "${sname}" to the writer\'s reads (docs/nvm.md, the Governor lesson)')
	}
	if writers == 0 {
		panic('loom2v: persistent signal "${sname}" has no writing handler — nothing would ' +
			'ever journal it; add it to a handler\'s writes or drop persist')
	}
	return period
}

fn nvm_on(m Model) bool {
	return m.nvm.on && (m.nvm_names.len > 0 || fault_persist_on(m) || (m.target.threadx && m.params.len > 0)
		|| sa_persist_on(m))
}

// fault_persist_on: the image keeps its fault memory in the journal — a ThreadX target's, which
// validate_fault_target requires [nvm] for.
fn fault_persist_on(m Model) bool {
	return fault_target_on(m) && m.nvm.on
}

// chain_records: the journal records one value of `len` bytes occupies (the journal's own rule).
fn chain_records(len int) int {
	return int(nvm.records_for(u16(len)))
}

// JournalOwner is a journal block's owner, as a collision names it: what it is, and how that side
// moves to another block ('' = it cannot: a fixed block, the fault memory status or the 0x27 state).
struct JournalOwner {
	what string
	pin  string
}

// journal_ids_used: every journal block assigned so far — the persisted signals, the 0x27 state,
// the fault memory's status and snapshot blocks, the parameters — each with its owner. The ONE list
// each derivation checks a new block against (they run in that order, so it holds what is derived).
fn journal_ids_used(m Model) map[u16]JournalOwner {
	mut used := map[u16]JournalOwner{}
	for sname, id in m.nvm_ids {
		used[id] = JournalOwner{'persistent signal "${sname}"', 'pin the signal with `nvm_id = <1..65534>`'}
	}
	if m.sa_block_id != 0 {
		used[m.sa_block_id] = JournalOwner{'the 0x27 failed-key state', ''}
	}
	if m.fault_status_id != 0 {
		used[m.fault_status_id] = JournalOwner{'the fault memory status', ''}
	}
	for k, id in m.fault_snap_ids {
		if id != 0 {
			o := JournalOwner{'a snapshot block of [[fault]] "${m.faults[k].name}"', 'pin [[fault]] "${m.faults[k].name}" with `snapshot_ids`'}
			used[id] = o
			used[m.fault_snap_ids_b[k]] = o
		}
	}
	for p in m.params {
		if p.id != 0 {
			used[p.id] = JournalOwner{'[[param]] "${p.name}"', 'pin [[param]] "${p.name}" with `nvm_id = <1..65534>`'}
		}
	}
	return used
}

// sa_block_ident: the identity the 0x27 state's block is hashed from — FIXED, never a schema: the
// record states its own layout (comm/uds sa_store.v), so no firmware update moves the block and the
// boot's prune never drops it. nvm_hash16(sa_block_ident) = 0x044E (pinned by a test, docs/nvm.md).
const sa_block_ident = 'uds:security'

// derive_sa_nvm: the 0x27 state's journal block — 0 where the image keeps no such state; a target
// node that performs 0x27 must (validate_sa_target, after the other storage refusals, refuses one
// without [nvm]). A persisted signal on the block is refused, naming the signal's pin (the block
// itself cannot move).
fn derive_sa_nvm(m Model) u16 {
	if !sa_persist_on(m) {
		return 0
	}
	id := nvm_hash16(sa_block_ident)
	used := journal_ids_used(m)
	if prev := used[id] {
		panic('loom2v: ${prev.what} collides with the 0x27 failed-key state\'s fixed journal block 0x${id.hex()} — ${prev.pin}')
	}
	return id
}

// derive_fault_nvm: the persisted fault memory's block ids, and the journal capacity it needs.
// The STATUS IMAGE has one fixed id — it is keyed inside by DTC number, so no update to the fault
// table moves it, and a firmware update can never prune it and resurrect cleared DTCs. Each
// snapshot has TWO blocks, A and B (comm/fault persist.v), their ids hashes of its DTC and its schema
// (the DIDs and their sizes), so an update that changes a snapshot usually moves to other blocks —
// the identity itself is the exact structure each block states, which restore compares (persist.v),
// so a pinned or coinciding id still restores none rather than the wrong bytes; a collision with a persisted
// signal, the status image or another snapshot is refused, naming the pin (`snapshot_ids`) that
// resolves it — never resolved by declaration order, which an update may change.
fn derive_fault_nvm(m Model) (u16, []u16, []u16) {
	if !fault_persist_on(m) {
		return 0, []u16{}, []u16{}
	}
	mut used := journal_ids_used(m)
	status := nvm_hash16('fault_memory:status')
	if prev := used[status] {
		panic('loom2v: ${prev.what} collides with the fault memory\'s status block 0x${status.hex()} — ${prev.pin}')
	}
	used[status] = JournalOwner{'the fault memory status', ''}
	mut snaps := []u16{}
	mut snaps_b := []u16{}
	for f in m.faults {
		if f.freeze.len == 0 {
			snaps << 0
			snaps_b << 0
			continue
		}
		lens := fault_freeze_lens(m, f)
		mut schema := []string{}
		for i, d in f.freeze {
			schema << '${d}=${lens[i]}'
		}
		// two blocks, A and B (persist.v: a capture writes the one the committed image does not claim)
		ident := 'fault_snapshot:${f.dtc}:${schema.join(',')}'
		a := if f.snapshot_ids.len == 2 { u16(f.snapshot_ids[0]) } else { nvm_hash16(ident) }
		b := if f.snapshot_ids.len == 2 { u16(f.snapshot_ids[1]) } else { nvm_hash16(ident + ':B') }
		for id in [a, b] {
			if prev := used[id] {
				// never resolved by the order the faults are declared in: an update that reorders
				// them, or adds a colliding signal, would move a stored snapshot to another id
				other := if prev.pin != '' { 'pin the other side (${prev.pin}), or ' } else { '' }
				panic('loom2v: [[fault]] "${f.name}": its snapshot block 0x${id.hex()} collides with ${prev.what} — ${other}pin this fault with `snapshot_ids = [0x${a.hex()}, 0x${b.hex()}]` changing only the colliding one (its blocks A and B: keeping the other as it is keeps a stored snapshot in it), and keep the pin')
			}
			used[id] = JournalOwner{'a snapshot block of [[fault]] "${f.name}"', 'pin [[fault]] "${f.name}" with `snapshot_ids`'}
		}
		snaps << a
		snaps_b << b
	}
	return status, snaps, snaps_b
}

// check_journal_capacity: everything the journal keeps — the persisted signals, the fault memory
// and the parameters — against the pool and the sector, ONCE, after every block is derived. The
// pool: a row per block (a fault's two snapshot blocks both: a freed one stays as a tombstone),
// within derive_nvm's migration headroom. The sector (docs/nvm.md, "When the journal makes room"):
// the live set plus a full rewrite of it fits one sector, so a flush fits what a compaction leaves —
// and beside them every write a tester without the key can make (the attempts per served level,
// REQ-DIAG-068), so wrong keys alone never fill a sector for the journal's other writers.
fn check_journal_capacity(m Model) {
	if !nvm_on(m) {
		return
	}
	fblocks := if fault_persist_on(m) { 1 + 2 * m.faults.filter(it.freeze.len > 0).len } else { 0 }
	sa := if sa_persist_on(m) { 1 } else { 0 }
	what := '${m.nvm_names.len} persistent signals + the fault memory (${fblocks} blocks) + ${m.params.len} parameters + ${sa} 0x27 state'
	if m.nvm_names.len + fblocks + m.params.len + sa > 48 {
		panic('loom2v: ${what} exceed the safe journal pool budget (48 of nvm.max_blocks)')
	}
	live := journal_live_records(m)
	burst := if sa_persist_on(m) {
		sa_level_count(m) * int(uds.attempts_of(u8(m.uds.security_attempts))) * chain_records(uds.sa_record_len)
	} else {
		0
	}
	if live + live + burst > int(m.nvm.sector_records) {
		of_sa := if burst > 0 { ' + ${burst} 0x27 wrong-key writes (security_attempts per served level)' } else { '' }
		panic('loom2v: the journal needs ${live + live + burst} records of sector headroom (live set ${live}, twice: ${what}${of_sa}, docs/nvm.md) but [nvm] sector_records = ${m.nvm.sector_records}')
	}
}

// journal_live_records: the journal's live set in records — every persisted signal, the fault
// memory's (fault_live_records), every parameter, the 0x27 state, and the clean marker. The
// capacity check and the wear check (a compaction copies it) both read it here.
fn journal_live_records(m Model) int {
	sa := if sa_persist_on(m) { chain_records(uds.sa_record_len) } else { 0 }
	return m.nvm_names.len + fault_live_records(m) + m.params.len + sa + 1
}

// fault_live_records: the journal records the persisted fault memory keeps live — the status image
// and BOTH blocks of every snapshot whole, each at the largest snapshot's size (the committed one
// and the one a capture writes beside it; a tombstone waits for the image that releases its block,
// and refusals or power cuts can leave any of them waiting). 0 without a persisted memory.
fn fault_live_records(m Model) int {
	if !fault_persist_on(m) {
		return 0
	}
	nsnap := m.faults.filter(it.freeze.len > 0).len
	mut snap_recs := fault_widest_snapshot(m)
	if snap_recs < 1 {
		snap_recs = 1
	}
	return chain_records(2 + m.faults.len * fault.image_rec) + 2 * nsnap * snap_recs
}

// nvm_store_fns: the ONE store seam over the journal every store points at — the fault memory's,
// the parameters', the 0x27 state's (one thread: the comm thread owns the journal and every store,
// so the seam is a plain call). `nvm_store_full` answers why the last put was refused (the
// journal's space, nvm.PutRefusal.for_space), which a refused 0x14 or parameter 0x2E answers 0x22
// rather than 0x72 (uds.store_refusal_nrc); the 0x27 state answers no NRC and does not ask it.
fn nvm_store_fns(m Model) []string {
	answers := fault_persist_on(m) || (m.target.threadx && m.params.len > 0) // a store whose refusal is an NRC
	if !answers && !sa_persist_on(m) {
		return []string{}
	}
	mut g := [
		'',
		'fn nvm_store_put(ctx voidptr, id u16, data &u8, len u16) bool {',
		'\treturn g_nvm.put(id, data, len)',
		'}',
		'',
		'fn nvm_store_get(ctx voidptr, id u16, out &u8, cap u16) u16 {',
		'\treturn g_nvm.get(id, out, cap)',
		'}',
	]
	if answers {
		g << ['', 'fn nvm_store_full(ctx voidptr) bool {', '\treturn g_nvm.last_refusal.for_space()', '}']
	}
	return g
}

// fault_store_lines: the memory wired to the journal and restored from it — after its slots are
// configured, before the operation cycle begins and before the first report is consumed.
fn fault_store_lines(m Model, fmem string, ind string) []string {
	if !fault_persist_on(m) {
		return []string{}
	}
	return [
		'${ind}${fmem}.store = fault.Store{',
		'${ind}\tput:      nvm_store_put',
		'${ind}\tget:      nvm_store_get',
		'${ind}\tfull:     nvm_store_full',
		'${ind}\tid:       u16(0x${m.fault_status_id.hex()}) // the status image',
		'${ind}\tretry_us: u64(${m.nvm.min_write_ms}) * 1000 // a refused write waits the system floor',
		'${ind}}',
		'${ind}${fmem}.restore() // the DTCs, counters and snapshots the journal holds; the interrupted cycle ended',
	]
}

// --- emitted fragments ---------------------------------------------------------

fn nvm_c_decls(m Model) []string {
	if !nvm_on(m) {
		return []string{}
	}
	return [
		'// [nvm]: the journal storage map + flash driver (boards layer / example glue)',
		'fn C.nvm_map_a() u32',
		'fn C.nvm_map_b() u32',
		'fn C.nvm_map_size() u32',
		'fn C.bflash_erase(addr u32, size u32) int',
		'fn C.bflash_program(addr u32, data &u8, len u32) int',
		'fn C.bflash_read(addr u32, out &u8, len u32) int',
		'fn C.bflash_blank(addr u32, len u32) int',
	]
}

fn nvm_globals(m Model) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := nvm_global('g_nvm', 'nvm.Journal', 'the persistence journal (mounted pre-kernel)')
	for sname in m.nvm_names {
		g << nvm_global('g_nvmres_${snake(sname)}', '[12]u8', 'restore staging (pre-kernel -> thread init; +headroom for the overlong check)')
		g << nvm_global('g_nvmres_${snake(sname)}_n', 'u16', '')
	}
	// the comm thread's persist bookkeeping (nvm_comm_locals assigns it at the thread's start, never
	// a field default: the _vinit rule) — bss, written by the comm thread alone, so nvm_flush reads it
	for sname in m.nvm_names {
		n := snake(sname)
		g << nvm_global('g_nvm_${n}_a', 'u32', 'last persisted value')
		g << nvm_global('g_nvm_${n}_b', 'u32', '')
		g << nvm_global('g_nvm_${n}_t', 'u64', 'last put attempt (the floor)')
		if m.xdown_persist[sname] or { false } {
			si := m.sig_of[sname] or { continue }
			g << nvm_global('g_nvm_${n}_have', 'bool', 'a value has come up from the satellite')
			if si.wide {
				g << nvm_global('g_nvm_${n}_seq', 'u32', '')
				g << nvm_global('g_nvm_${n}_lanes', '[${sig_lanes(si)}]u32', '')
			} else {
				g << nvm_global('g_nvm_${n}_xa', 'u32', '')
				g << nvm_global('g_nvm_${n}_xb', 'u32', '')
			}
		}
	}
	if m.nvm_names.len > 0 {
		g << nvm_global('g_nvm_pack', '[8]u8', 'a value packed for its put')
	}
	return g
}

// nvm_global: one of the journal's globals under its own name (the SWD-observable rule: a bench
// reads the journal and what was last persisted by name), with its note
fn nvm_global(name string, typ string, note string) []string {
	mut l := exported_global(name, typ)
	if note != '' {
		l[1] += ' // ${note}'
	}
	return l
}

// nvm_flash_wrappers: V-side FlashOps hooks over the boards flash driver.
fn nvm_flash_wrappers(m Model) []string {
	if !nvm_on(m) {
		return []string{}
	}
	return [
		'',
		'fn nvm_fl_erase(ctx voidptr, addr u32, size u32) bool {',
		'\treturn C.bflash_erase(addr, size) != 0',
		'}',
		'',
		'fn nvm_fl_blank(ctx voidptr, addr u32, len u32) bool {',
		'\treturn C.bflash_blank(addr, len) != 0',
		'}',
		'',
		'fn nvm_fl_program(ctx voidptr, addr u32, data &u8, len u32) bool {',
		'\treturn C.bflash_program(addr, data, len) != 0',
		'}',
		'',
		'fn nvm_fl_read(ctx voidptr, addr u32, out &u8, len u32) bool {',
		'\treturn C.bflash_read(addr, out, len) != 0',
		'}',
	]
}

// nvm_boot_lines: mount + prune + restore, in boot() BEFORE the kernel starts —
// the single-threaded window, so the journal's one-thread contract holds by
// construction (ownership then passes to the comm thread).
fn nvm_boot_lines(m Model, ioc_idx map[string]int) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := []string{}
	g << '\t// [nvm]: mount + restore BEFORE the kernel — the single-threaded window.'
	g << '\t// Restored values seed both the thread-init staging AND the persist ioc'
	g << '\t// cells (so the comm service sees no phantom change on the first pass).'
	g << '\tg_nvm.ops = bootfl.FlashOps{'
	g << '\t\terase:   nvm_fl_erase'
	g << '\t\tprogram: nvm_fl_program'
	g << '\t\tread:    nvm_fl_read'
	g << '\t\tblank:   nvm_fl_blank // ECC-aware: torn words never become the frontier'
	g << '\t}'
	g << '\tg_nvm.cfg = nvm.SectorCfg{'
	g << '\t\ta_addr: C.nvm_map_a()'
	g << '\t\tb_addr: C.nvm_map_b()'
	g << '\t\tsize:   C.nvm_map_size()'
	g << '\t}'
	g << '\tif g_nvm.mount() && g_nvm.slots() != ${m.nvm.sector_records} {'
	g << '\t\t// the [nvm] sector_records claim (the wear/capacity proof\'s input)'
	g << '\t\t// does not match the REAL map — refuse service (detectable: every'
	g << '\t\t// put fails, no clean claim) rather than run on a voided proof'
	g << '\t\tg_nvm.mounted = false'
	g << '\t}'
	g << '\tif g_nvm.mounted {'
	mut keep := []string{}
	for sname in m.nvm_names {
		keep << 'u16(${m.nvm_ids[sname] or { 0 }})'
	}
	if fault_persist_on(m) {
		keep << 'u16(0x${m.fault_status_id.hex()}) /* the fault memory status */'
		for k, id in m.fault_snap_ids {
			if id != 0 {
				keep << 'u16(0x${id.hex()})'
				keep << 'u16(0x${m.fault_snap_ids_b[k].hex()})'
			}
		}
	}
	for p in m.params {
		keep << 'u16(0x${p.id.hex()}) /* [[param]] ${p.name} */'
	}
	if sa_persist_on(m) {
		keep << 'u16(0x${m.sa_block_id.hex()}) /* the 0x27 failed-key state */'
	}
	g << '\t\tkeep := [${keep.join(', ')}]!'
	g << '\t\tg_nvm.prune(&keep[0], ${keep.len})'
	if !m.nm.on {
		// no NM, so no sleep edge to erase in, and an erase at run time stalls the whole MCU on a
		// single-bank flash for the sector's erase time (1-2 s on an H7): boot, before the kernel,
		// is this node's ONLY erase point. A sector a compaction left behind is erased here, and
		// past half a sector used the journal is compacted and the old sector erased here too, so
		// a run starts with at least half a sector free — the run never needs an erase
		g << '\t\tg_nvm.erase_pending() // the boot quiet point (no NM)'
		g << '\t\tif g_nvm.free_records() < g_nvm.slots() / 2 && g_nvm.compact() {'
		g << '\t\t\tg_nvm.erase_pending() // the run starts with half a sector or more free'
		g << '\t\t}'
	}
	for sname in m.nvm_names {
		si := m.sig_of[sname] or { continue }
		id := m.nvm_ids[sname] or { 0 }
		n := snake(sname)
		packed := si.packed_size()
		cell := ioc_idx[sname] or { 0 }
		mut cond := 'g_nvm.get(${id}, &g_nvmres_${n}[0], ${packed + 1}) == ${packed}'
		if si.persist == 'shutdown' {
			// a "shutdown" value is DEFINED as the last ORDERLY shutdown's: a
			// partial final flush (cut between a put and the marker) must not
			// masquerade as one — unclean mount -> declared default.
			cond = 'g_nvm.clean && ${cond}'
		}
		g << '\t\t// cap = packed+1: an OVERLONG stored record (schema drift under a'
		g << '\t\t// pinned id) truncates to packed+1 != packed and is refused'
		g << '\t\tif ${cond} {'
		g << '\t\t\tg_nvmres_${n}_n = ${packed}'
		if m.xdown_persist[sname] or { false } {
			// written by a satellite FB: down its channel, before the satellite is released, which
			// seeds the writer's cell before its first dispatch (REQ-PLACE-006)
			cells := []string{len: si.fields.len, init: '(${nvm_unpack_expr(si, index, 'g_nvmres_${n}')})'}
			g << '\t\t\tl := ${cells_to_lanes(si.fields, cells)}'
			g << '\t\t\tC.xcore_opub_n(u32(${m.xdown_off[sname] or { 0 }}), ${sig_lanes(si)}, &l[0]) // ${sname} -> the satellite'
		} else {
			g << '\t\t\tC.ioc_pub(${cell}, ${nvm_unpack_expr(si, 0, 'g_nvmres_${n}')}, ${nvm_unpack_expr(si,
				1, 'g_nvmres_${n}')})'
		}
		g << '\t\t}'
	}
	g << '\t}'
	return g
}

// nvm_unpack_expr: the u32 value of field `idx` from a packed staging buffer.
fn nvm_unpack_expr(si SigInfo, idx int, buf string) string {
	if idx >= si.fields.len {
		return 'u32(0)'
	}
	mut off := 0
	for i in 0 .. idx {
		off += field_width(si.fields[i].typ)
	}
	w := field_width(si.fields[idx].typ)
	mut terms := []string{}
	for b in 0 .. w {
		if b == 0 {
			terms << 'u32(${buf}[${off}])'
		} else {
			terms << '(u32(${buf}[${off + b}]) << ${8 * b})'
		}
	}
	return terms.join(' | ')
}

// nvm_restore_lines: seed a thread's local cells from the staging buffers —
// the FIRST activation reads the stored value (REQ-NVM-001).
fn nvm_restore_lines(m Model, sig_writer_thr map[string]string, thr string, multi bool) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := []string{}
	for sname in m.nvm_names {
		si := m.sig_of[sname] or { continue }
		owner := sig_writer_thr[sname] or { '' }
		if (multi && owner != thr) || (m.xdown_persist[sname] or { false }) {
			continue // another thread's, or a satellite FB's (nvm_sat_restore_lines)
		}
		n := snake(sname)
		g << '\tif g_nvmres_${n}_n == ${si.packed_size()} { // restored before first dispatch'
		for fi, f in si.fields {
			g << '\t\tst.cell_${n}.${snake(f.name)} = ${f.typ}(${nvm_unpack_expr(si, fi,
				'g_nvmres_${n}')})'
		}
		g << '\t}'
	}
	return g
}

// nvm_comm_locals: the comm thread's persist bookkeeping.
fn nvm_comm_locals(m Model, ioc_idx map[string]int) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := ['\t// [nvm]: last-persisted values + pacing (change+floor-gated puts), the bss globals']
	g << '\t// nvm_globals declares. Initialized from the staging cells, which boot() seeded'
	g << '\t// with the RESTORED values — the first pass sees no phantom change.'
	for sname in m.nvm_names {
		n := snake(sname)
		cell := ioc_idx[sname] or { 0 }
		g << '\tg_nvm_${n}_a = u32(0)'
		g << '\tg_nvm_${n}_b = u32(0)'
		if m.xdown_persist[sname] or { false } {
			// a satellite FB's: the restored value, and its up channel's reader state
			si := m.sig_of[sname] or { continue }
			g << '\tif g_nvmres_${n}_n == ${si.packed_size()} {'
			g << '\t\tg_nvm_${n}_a = ${nvm_unpack_expr(si, 0, 'g_nvmres_${n}')}'
			g << '\t\tg_nvm_${n}_b = ${nvm_unpack_expr(si, 1, 'g_nvmres_${n}')}'
			g << '\t}'
			g << '\tg_nvm_${n}_have = false // a value has come up from the satellite'
			if si.wide {
				g << '\tg_nvm_${n}_seq = u32(0)'
				for l in 0 .. sig_lanes(si) {
					g << '\tg_nvm_${n}_lanes[${l}] = u32(0)'
				}
			} else {
				g << '\tg_nvm_${n}_xa = u32(0)'
				g << '\tg_nvm_${n}_xb = u32(0)'
			}
		} else {
			g << '\tC.ioc_get(${cell}, &g_nvm_${n}_a, &g_nvm_${n}_b)'
		}
		g << '\tg_nvm_${n}_t = u64(0) // first change persists after ONE floor from boot: chosen pacing'
	}
	if m.nm.on {
		g << '\tmut nvm_prev_nm := g_nm.state()'
	}
	return g
}

// nvm_service: the comm-loop drain — floored puts for "now" signals, and the
// NM prepare-bus-sleep edge flushing EVERYTHING (both policies), marking the
// tail clean, and running the deferred erase inside the quiet window.
fn nvm_service(m Model, ioc_idx map[string]int) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := []string{}
	floor_us := u64(m.nvm.min_write_ms) * 1000
	for sname in m.nvm_names {
		si := m.sig_of[sname] or { continue }
		if si.persist != 'now' {
			continue
		}
		n := snake(sname)
		cell := ioc_idx[sname] or { 0 }
		id := m.nvm_ids[sname] or { 0 }
		g << '\t\t{ // persist "now": ${sname}'
		g << nvm_read_lines(m, cell, sname, 'a', 'b', '\t\t\t')
		g << '\t\t\tif (a != g_nvm_${n}_a || b != g_nvm_${n}_b) && t1 - g_nvm_${n}_t >= u64(${floor_us}) {'
		g << nvm_pack_lines(si, 4)
		g << '\t\t\t\tif g_nvm.put(${id}, &g_nvm_pack[0], ${si.packed_size()}) {'
		g << '\t\t\t\t\tg_nvm_${n}_a = a'
		g << '\t\t\t\t\tg_nvm_${n}_b = b'
		if m.nm.on {
			// REQ-NVM-014: an in-sleep write re-runs the FULL flush choreography —
			// shutdown-class dirt goes durable too before the marker is re-laid,
			// so clean never lies about a mixed config (codex on emb#135); a
			// power-off at any point during bus_sleep then mounts clean with the
			// newest values. The prepare/entry edges have their own invocation.
			g << '\t\t\t\t\tif g_nm.state() == .bus_sleep {'
			g << '\t\t\t\t\t\t_ = nvm_flush(t1, false)'
			g << '\t\t\t\t\t}'
		}
		g << '\t\t\t\t}'
		g << '\t\t\t\tg_nvm_${n}_t = t1 // failed puts wait the floor too: a burned'
		g << '\t\t\t\t// slot per COMM PASS would be a wear storm; per FLOOR is policy'
		g << '\t\t\t}'
		g << '\t\t}'
	}
	if m.nm.on {
		g << '\t\t{ // persist flush at the NM quiet point (docs/nvm.md choreography)'
		g << '\t\t\tnm_now := g_nm.state()'
		g << '\t\t\t// flush on BOTH sleep edges: prepare entry AND bus_sleep entry —'
		g << '\t\t\t// a write landing inside the wait-sleep window still flushes'
		g << '\t\t\t// before power-off (writes DURING bus_sleep remain the app\'s'
		g << '\t\t\t// risk until NM-gated dispatch lands)'
		g << '\t\t\tif nm_now != nvm_prev_nm && (nm_now == .prepare_bus_sleep || nm_now == .bus_sleep) {'
		g << '\t\t\t\t// FLUSH FIRST: the capacity gate reserved a full flush set of'
		g << '\t\t\t\t// headroom, so values go durable in microseconds — never behind'
		g << '\t\t\t\t// a seconds-long erase (a cut mid-erase must not cost values).'
		g << '\t\t\t\t_ = nvm_flush(t1, true)'
		g << '\t\t\t}'
		g << '\t\t\tnvm_prev_nm = nm_now'
		g << '\t\t}'
	}
	return g
}


// nvm_read_lines: the latest value of persisted signal `sname` into new `va` / `vb` — its staging
// IOC cell, or for a satellite FB's signal its up channel behind the layout gate: the last
// journaled value until the satellite's first value of a matched build, so its absence never reads
// as a change (REQ-PLACE-006). The comm thread is the channel's one owner reader (derive_nvm).
fn nvm_read_lines(m Model, cell int, sname string, va string, vb string, ind string) []string {
	mut g := ['${ind}mut ${va} := u32(0)', '${ind}mut ${vb} := u32(0)']
	if !(m.xdown_persist[sname] or { false }) {
		g << '${ind}C.ioc_get(${cell}, &${va}, &${vb})'
		return g
	}
	si := m.sig_of[sname] or { return g }
	n := snake(sname)
	mut lane_a := 'g_nvm_${n}_xa'
	mut lane_b := 'g_nvm_${n}_xb'
	if si.wide {
		g << '${ind}if C.xcore_layout_ok() != 0 && C.xcore_poll_n(u32(${m.xcore_xw_off[sname] or { 0 }}), ${sig_lanes(si)}, &g_nvm_${n}_seq, &g_nvm_${n}_lanes[0]) != 0 {'
		arr := 'g_nvm_${n}_lanes'
		lane_a = lanes_to_cell(si, si.fields[0].name, arr, 0)
		lane_b = if si.fields.len > 1 { lanes_to_cell(si, si.fields[1].name, arr, 0) } else { 'u32(0)' }
	} else {
		g << '${ind}if C.xcore_layout_ok() != 0 && C.xcore_poll(${m.xcore_idx[sname] or { 0 }}, &g_nvm_${n}_xa, &g_nvm_${n}_xb) != 0 {'
		if si.fields.len < 2 {
			lane_b = 'u32(0)'
		}
	}
	g << '${ind}\tg_nvm_${n}_have = true'
	g << '${ind}}'
	g << '${ind}if g_nvm_${n}_have {'
	g << '${ind}\t${va} = ${lane_a}'
	g << '${ind}\t${vb} = ${lane_b}'
	g << '${ind}} else {'
	g << '${ind}\t${va} = g_nvm_${n}_a // nothing from the satellite yet: unchanged'
	g << '${ind}\t${vb} = g_nvm_${n}_b'
	g << '${ind}}'
	return g
}

// nvm_sat_restore_lines: on a satellite image, the restored value of each persisted signal an FB
// of thread `thr` writes, from its down channel into the writer's cell — before the first dispatch,
// as the owner's thread restore does (REQ-PLACE-006). Its absence (nothing restored) keeps the
// cell's default.
fn nvm_sat_restore_lines(m Model, doc toml.Doc, thr string) []string {
	mut g := []string{}
	wthr := cell_writer_thr(m, doc)
	for sname in m.xdown_names {
		if !(m.xdown_persist[sname] or { false }) || (wthr[sname] or { '' }) != thr {
			continue
		}
		si := m.sig_of[sname] or { continue }
		lanes := m.xdown_lanes[sname] or { 0 }
		g << '\t{ // ${sname}: the value the owner\'s journal restored, before the first dispatch'
		g << '\t\tmut xr := [${lanes + 2}]u32{}'
		g << '\t\tif C.xcore_down_read(u32(${m.xdown_off[sname] or { 0 }}), u32(${lanes}), &xr[0]) != 0 {'
		g << lane_unpack_lines(si, 'xr', 2, 'st.cell_${snake(sname)}', '\t\t\t')
		g << '\t\t}'
		g << '\t}'
	}
	return g
}

// nvm_flush_fn: the flush-first choreography, emitted ONCE as `fn nvm_flush(t1 u64, erase bool) u32`
// and called at every site: the NM edges, before an ECUReset AND after an in-sleep write
// (REQ-NVM-014: the marker must cover ALL persist dirt — a "now" write during sleep flushes
// shutdown-class changes too before claiming clean). Every persist signal flushed, clean marked ONLY
// when all values are durable; it returns 0 when they are and the marker is laid, bit 0 otherwise. A
// failed mark leaves the claim broken (values durable, conservative); the next in-sleep write or edge
// retries it. `erase` (the edges and the ECUReset): 2 passes (one erase-recovery) and the deferred
// erase last. Without it (a write made in bus sleep, REQ-NVM-015) one pass and no erase at all: the
// write may be a DoIP tester's 0x14, whose answer waits in the mailbox for the network threads below
// this one — a 1-2 s erase here would hold it past P2 (REQ-DIAG-064). A sector a compaction left
// behind waits for the next sleep edge; until then a refused put or marker stays refused (0x22 to a
// tester, uds.store_refusal_nrc; the 0x27 state is held in RAM and retried), never erased for. It
// reads and writes the comm thread's bookkeeping (nvm_globals) and is called on the comm thread only.
fn nvm_flush_fn(m Model, ioc_idx map[string]int) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := ['', '// nvm_flush: the flush choreography (docs/nvm.md): 0 when every value is durable and the clean',
		'// marker is laid, bit 0 otherwise (a word, so a bit per core whose data was not written can join',
		'// it). `erase` at the sleep edges and before an ECUReset; never in bus sleep (REQ-NVM-015). The',
		'// comm thread\'s alone, after nvm_comm_locals.', 'fn nvm_flush(t1 u64, erase bool) u32 {',
		'\tmut nvm_flush_ok := true', '\tfor nvm_pass := 0; nvm_pass < 2; nvm_pass++ {',
		'\t\tnvm_flush_ok = true']
	for sname in m.nvm_names {
		si := m.sig_of[sname] or { continue }
		n := snake(sname)
		cell := ioc_idx[sname] or { 0 }
		id := m.nvm_ids[sname] or { 0 }
		g << '\t\t{ // flush ${sname}'
		g << nvm_read_lines(m, cell, sname, 'fa', 'fb', '\t\t\t')
		g << '\t\t\tif fa != g_nvm_${n}_a || fb != g_nvm_${n}_b {'
		g << nvm_pack_lines_named(si, '\t\t\t\t', 'fa', 'fb')
		g << '\t\t\t\tif g_nvm.put(${id}, &g_nvm_pack[0], ${si.packed_size()}) {'
		g << '\t\t\t\t\tg_nvm_${n}_a = fa'
		g << '\t\t\t\t\tg_nvm_${n}_b = fb'
		g << '\t\t\t\t\tg_nvm_${n}_t = t1 // the flush restarts the floor: no wake-churn double put'
		g << '\t\t\t\t} else {'
		g << '\t\t\t\t\tnvm_flush_ok = false // a value is NOT durable: no clean claim'
		g << '\t\t\t\t}'
		g << '\t\t\t}'
		g << '\t\t}'
	}
	if fault_persist_on(m) {
		g << '\t\tif !g_fmem.persist(t1, true) { // the fault memory: every change, deferred counters too'
		g << '\t\t\tnvm_flush_ok = false'
		g << '\t\t}'
	}
	if sa_persist_on(m) {
		g << '\t\tif !g_diag.server.persist_security(true) { // the 0x27 failed-key state'
		g << '\t\t\tnvm_flush_ok = false'
		g << '\t\t}'
	}
	g << '\t\tif nvm_flush_ok || nvm_pass > 0 || !erase {'
	g << '\t\t\tbreak // without erase, one pass: no erase in bus sleep (REQ-NVM-015)'
	g << '\t\t}'
	g << '\t\t// recovery pass: a refused put (dirty partner blocking the'
	g << '\t\t// inline compact) earns ONE quiet-point erase, then a retry'
	g << '\t\tg_nvm.erase_pending()'
	g << '\t}'
	if fault_persist_on(m) && m.nm.on {
		// no clean marker while the fault cycle's end waits for its barrier: the end's own write,
		// in bus sleep, re-runs this choreography and lays it then
		g << '\tif g_fmem.ending {'
		g << '\t\tnvm_flush_ok = false'
		g << '\t}'
	}
	g << '\tif nvm_flush_ok {'
	g << '\t\t// clean ONLY when every value is durable (a failed mark stays unclean: retried on'
	g << '\t\t// the next in-sleep write or edge); nvm_flush_ok then says values AND marker'
	g << '\t\tnvm_flush_ok = g_nvm.mark_clean()'
	g << '\t}'
	g << '\tif erase {'
	g << '\t\tg_nvm.erase_pending() // cleanup AFTER values + marker are durable'
	g << '\t}'
	g << '\treturn if nvm_flush_ok { u32(0) } else { u32(1) }'
	g << '}'
	return g
}

// nvm_sleep_write_lines: ONE flush choreography for every writer the pass ran — the fault memory,
// the parameters, the 0x27 state — when one of them wrote while the bus sleeps, so the clean marker
// never sits below a record it does not cover (REQ-NVM-014) and is laid once a pass, however many
// wrote. An NM node's; after each writer's own write of the pass.
fn nvm_sleep_write_lines(m Model) []string {
	if !m.nm.on {
		return []string{}
	}
	mut g := []string{}
	mut wrote := []string{}
	if fault_persist_on(m) {
		g << '\t\tfmem_wrote := g_fmem.take_wrote()'
		wrote << 'fmem_wrote'
	}
	if m.target.threadx && m.params.len > 0 {
		g << '\t\tparam_wrote := g_param.take_wrote()'
		wrote << 'param_wrote'
	}
	if sa_persist_on(m) {
		g << '\t\tsa_wrote := g_diag.server.take_sa_wrote()'
		wrote << 'sa_wrote'
	}
	if wrote.len == 0 {
		return []string{}
	}
	cond := if wrote.len > 1 { '(${wrote.join(' || ')})' } else { wrote[0] }
	g << '\t\tif ${cond} && g_nm.state() == .bus_sleep {'
	g << '\t\t\t_ = nvm_flush(t1, false)'
	g << '\t\t}'
	return g
}

// nvm_pack_lines_named: pack from named staging vars (the flush uses fa/fb so it can
// nest inside the "now"-put block whose a/b are live).
fn nvm_pack_lines_named(si SigInfo, ind string, va string, vb string) []string {
	mut g := []string{}
	mut off := 0
	for fi, f in si.fields {
		src := if fi == 0 { va } else { vb }
		w := field_width(f.typ)
		for byi in 0 .. w {
			if byi == 0 {
				g << '${ind}g_nvm_pack[${off}] = u8(${src})'
			} else {
				g << '${ind}g_nvm_pack[${off}] = u8(${src} >> ${8 * byi})'
			}
			off++
		}
	}
	return g
}

// nvm_pack_lines: pack the staged {a, b} pair into g_nvm_pack per field widths.
fn nvm_pack_lines(si SigInfo, indent int) []string {
	tabs := '\t'.repeat(indent)
	mut g := []string{}
	mut off := 0
	for fi, f in si.fields {
		src := if fi == 0 { 'a' } else { 'b' }
		w := field_width(f.typ)
		for b in 0 .. w {
			if b == 0 {
				g << '${tabs}g_nvm_pack[${off}] = u8(${src})'
			} else {
				g << '${tabs}g_nvm_pack[${off}] = u8(${src} >> ${8 * b})'
			}
			off++
		}
	}
	return g
}

fn nvm_manifest(m Model) []string {
	if !nvm_on(m) {
		return []string{}
	}
	mut g := ['# nvm signals: name,id,policy']
	for sname in m.nvm_names {
		si := m.sig_of[sname] or { continue }
		g << '${sname},0x${(m.nvm_ids[sname] or { 0 }).hex()},${si.persist}'
	}
	return g
}

// cell_writer_thr: which thread owns each persistent or retained signal's cell (the writer FB's
// thread) — restore targets that thread's state struct.
fn cell_writer_thr(m Model, doc toml.Doc) map[string]string {
	mut out := map[string]string{}
	for fb in ecumodel.app_units(doc) {
		fm := fb.as_map()
		fbname := (fm['name'] or { toml.Any('') }).string()
		thr := m.part.fb_thread[fbname] or { '' }
		for h in (fm['handler'] or { toml.Any([]toml.Any{}) }).array() {
			for w in (h.as_map()['writes'] or { toml.Any([]toml.Any{}) }).array() {
				wsi := m.sig_of[w.string()] or { SigInfo{} }
				if wsi.persist != '' || wsi.retain {
					out[w.string()] = thr
				}
			}
		}
	}
	return out
}
