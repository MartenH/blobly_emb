module main

import os

// Every vector table an image links covers EVERY interrupt its part defines, each handler at
// its IRQn + 16, checked against the part's device header rather than against a comment
// in the table. The gap this pins (#360): the shared table stopped at IRQ149, the H72x/H73x run
// to IRQ162, so FDCAN3's handler was referenced by nothing, --gc-sections deleted it, and the
// first frame on a third bus would have made the core fetch a vector past the end of the table.

const repo = @VMODROOT
const cmsis = os.join_path(repo, 'third_party', 'cmsis_device_h7', 'Include')
const hal_nxp = os.join_path(repo, 'third_party', 'hal_nxp', 's32', 'drivers', 's32k3', 'BaseNXP',
	'header')
// the default handler of each kind of table: every slot not named for its interrupt holds it
const asm_default = '__tx_BadHandler'
const table_markers = ['.section .vectors', 'section(".isr_vector")']

// Family: the parts a board may name, told apart by the prefix of the define it passes, and where
// each part's IRQn_Type enum is read from. `can` is an interrupt every part of the family has,
// so a header that parses but is not a device header of that family is refused.
struct Family {
	prefix string // the part's define starts with it: STM32H735xx, S32K358
	dir    string // the family's device headers
	lower  bool   // the header is named for the part in lower case
	suffix string // what follows the part in the header's name
	can    string
	least  int = 100 // fewer interrupts than this were read from something else
}

const families = [
	// ST's CMSIS device headers (make deps-cmsis): stm32h735xx.h
	Family{
		prefix: 'STM32H'
		dir:    cmsis
		lower:  true
		suffix: '.h'
		can:    'FDCAN1_IT0_IRQn'
	},
	// NXP's, from hal_nxp (make deps-s32k3, which deps-cmsis runs): S32K358_COMMON.h holds the
	// IRQn_Type; S32K358.h only includes the peripheral headers
	Family{
		prefix: 'S32K3'
		dir:    hal_nxp
		lower:  false
		suffix: '_COMMON.h'
		can:    'FlexCAN0_0_IRQn'
	},
	// the simulated board (docs/simulated-board.md): QEMU's machine, whose lines our own header
	// names, its CAN buses on UARTs
	Family{
		prefix: 'MPS2_'
		dir:    os.join_path(repo, 'boards', 'sim_m7')
		lower:  true
		suffix: '.h'
		can:    'UARTRX0_IRQn'
		least:  7
	},
]

// family_of: the family a define names a part of, none for any other define
fn family_of(define string) ?Family {
	for f in families {
		if define.starts_with(f.prefix) {
			return f
		}
	}
	return none
}

fn is_part(define string) bool {
	family_of(define) or { return false }
	return true
}

// device_irqs: the part's peripheral interrupts (IRQn >= 0) by number, read from the IRQn_Type
// enum of its device header. `part` is the define a board passes, e.g. STM32H735xx or S32K358.
// Both families' enums share the CMSIS shape this reads: every enumerator `<name>_IRQn = <n>`,
// the core exceptions negative, no preprocessor line inside, gaps where no interrupt is wired.
fn device_irqs(part string) map[int]string {
	f := family_of(part) or { panic('${part}: no family in this test names that part') }
	hdr := os.join_path(f.dir, (if f.lower { part.to_lower() } else { part }) + f.suffix)
	src := os.read_file(hdr) or {
		panic('${hdr}: ${err} — the device headers are a dependency of this test: run `make deps-cmsis`')
	}
	end := src.index('} IRQn_Type;') or { panic('${hdr}: no IRQn_Type enum') }
	body := src[..end].all_after_last('typedef enum')
	mut out := map[int]string{}
	for raw in body.split_into_lines() {
		l := raw.all_before('/*').all_before('//').trim_space()
		// a conditional enum would make the numbering depend on defines this parser ignores
		assert !l.starts_with('#'), '${hdr}: a preprocessor line inside IRQn_Type: ${l}'
		if !l.contains('=') {
			continue
		}
		name := l.all_before('=').trim_space()
		n := l.all_after('=').all_before(',').trim_space().int()
		assert name.ends_with('_IRQn'), '${hdr}: unexpected enumerator ${name}'
		if n >= 0 {
			assert n !in out, '${hdr}: IRQ${n} defined twice (${out[n]}, ${name})'
			out[n] = name
		}
	}
	assert out.len >= f.least, '${hdr}: read only ${out.len} interrupts'
	assert f.can in out.values(), '${hdr}: no ${f.can} — not a ${f.prefix} device header'
	// NXP's header also states the table's length; the enum must agree with it
	if src.contains('#define NUMBER_OF_INT_VECTORS ') {
		total := src.all_after('#define NUMBER_OF_INT_VECTORS ').fields()[0].int()
		assert total == 16 + max_irq(out) + 1, '${hdr}: NUMBER_OF_INT_VECTORS ${total}, the enum runs to IRQ${max_irq(out)}'
	}
	return out
}

fn max_irq(irqs map[int]string) int {
	mut m := -1
	for n, _ in irqs {
		if n > m {
			m = n
		}
	}
	return m
}

// handler_of: the handler a CMSIS interrupt name is served by (FDCAN3_IT0_IRQn ->
// FDCAN3_IT0_IRQHandler), the naming ST's own startup files use. It is this repo's rule for
// every part, an S32K358 handler included (FlexCAN0_1_IRQn -> FlexCAN0_1_IRQHandler).
fn handler_of(irqn string) string {
	return irqn.trim_string_right('IRQn') + 'IRQHandler'
}

// asm_table: the .word entries of a vectors file's `_vectors:` table, in order. Anything but a
// .word between the label and the next section is refused, so a .rept or an #if cannot make
// the count this reads differ from the count the assembler emits.
fn asm_table(path string) []string {
	mut src := os.read_file(path) or { panic(err) }
	for src.contains('/*') {
		src = src.all_before('/*') + src.all_after('/*').all_after('*/')
	}
	mut out := []string{}
	mut inside := false
	for raw in src.split_into_lines() {
		l := raw.all_before('//').trim_space()
		if l == '_vectors:' {
			inside = true
			continue
		}
		if !inside || l == '' {
			continue
		}
		if l.starts_with('.section') {
			break
		}
		assert l.starts_with('.word '), '${path}: `${l}` inside the vector table — only .word entries are read'
		out << l.all_after('.word ').trim_space()
	}
	assert out.len > 16, '${path}: no _vectors table read'
	return out
}

// c_irq_lines: the part -> VECTOR_IRQS chain of the bare-metal startup.c
fn c_irq_lines(path string) map[string]int {
	src := os.read_file(path) or { panic(err) }
	mut out := map[string]int{}
	mut parts := []string{}
	for raw in src.split_into_lines() {
		l := raw.trim_space()
		if l.starts_with('#if ') || l.starts_with('#elif ') {
			parts = l.split('defined(').map(it.all_before(')')).filter(is_part(it))
		} else if l.starts_with('#define VECTOR_IRQS ') {
			for p in parts {
				out[p] = l.all_after('#define VECTOR_IRQS ').trim_space().int()
			}
			parts = []
		}
	}
	return out
}

// mk_vars: a board.mk's variables, continuation lines joined; `+=` appends, the rest assign
fn mk_vars(path string) map[string]string {
	src := os.read_file(path) or { panic(err) }.replace('\\\n', ' ')
	mut out := map[string]string{}
	for l in src.split_into_lines() {
		if l.starts_with('#') || !l.contains('=') {
			continue
		}
		lhs := l.all_before('=')
		name := lhs.trim_right(':+?').trim_space()
		if name.contains(' ') || name.contains('$') {
			continue
		}
		val := l.all_after('=').trim_space()
		out[name] = if lhs.ends_with('+') { (out[name] or { '' }) + ' ' + val } else { val }
	}
	return out
}

fn has_table(path string) bool {
	src := os.read_file(path) or { return false }
	return table_markers.any(src.contains(it))
}

struct Use {
	board string
	list  string // the board.mk BSP variable that links the table
	table string // repo-relative
	part  string
}

// bare_irqs: the interrupts a board's bare images take, slot -> handler: the X(n, handler) entries
// of BOARD_BARE_IRQS in the board's headers (boards/common/startup.c puts each in its slot)
fn bare_irqs(board string) map[int]string {
	mut out := map[int]string{}
	for f in os.walk_ext(os.join_path(repo, 'boards', board), '.h') {
		src := os.read_file(f) or { panic(err) }
		for l in src.split_into_lines() {
			if !l.starts_with('#define BOARD_BARE_IRQS(X)') {
				continue
			}
			for e in l.all_after('BOARD_BARE_IRQS(X)').split('X(')[1..] {
				args := e.all_before(')').split(',').map(it.trim_space())
				assert args.len == 2, '${f}: BOARD_BARE_IRQS entry X(${e}'
				out[args[0].int()] = args[1]
			}
		}
	}
	return out
}

// table_uses: every (vector table, part) an image can link — each board's BSP lists, each list
// with the part its own defines name (the satellite lists with the satellite core's)
fn table_uses() []Use {
	mut out := []Use{}
	mut boards := os.ls(os.join_path(repo, 'boards')) or { panic(err) }
	boards.sort()
	for b in boards {
		mk := os.join_path(repo, 'boards', b, 'board.mk')
		if !os.is_file(mk) {
			continue
		}
		if b == 'linux' {
			continue // a process: its interrupts are signals and no table holds them
		}
		vars := mk_vars(mk)
		for list, defs in {
			'BOARD_BSP_THREADX':     'BOARD_DEFS'
			'BOARD_BSP_BARE':        'BOARD_DEFS'
			'BOARD_BSP_SAT_THREADX': 'BOARD_DEFS_SAT'
			'BOARD_BSP_SAT_BARE':    'BOARD_DEFS_SAT'
		} {
			files := vars[list] or { continue }
			// a satellite's defines may be the owner's and more: BOARD_DEFS_SAT = $(BOARD_DEFS) -D...
			parts := (vars[defs] or { '' }).replace('$(BOARD_DEFS)', vars['BOARD_DEFS'] or { '' }).fields().filter(it.starts_with('-D')).map(it[2..]).filter(is_part(it))
			assert parts.len == 1, '${mk}: ${defs} names ${parts.len} parts: ${parts}'
			tables := files.fields().map(it.replace('$(BOARD_COMMON)', 'boards/common').replace('$(BOARD_DIR)',
				'boards/${b}')).filter(has_table(os.join_path(repo, it)))
			assert tables.len == 1, '${mk}: ${list} links ${tables.len} vector tables: ${tables}'
			out << Use{b, list, tables[0], parts[0]}
		}
	}
	assert out.len >= 9, 'found only ${out.len} board vector tables'
	return out
}

fn is_ident(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `_`
}

// code_handlers: every *_IRQHandler identifier the C under boards/ or examples/ names outside a
// comment, whatever the spelling of its definition — each one is a handler somebody means to
// be reachable
fn code_handlers() map[string]string {
	mut out := map[string]string{}
	for top in ['boards', 'examples'] {
		for ext in ['.c', '.h'] {
			for f in os.walk_ext(os.join_path(repo, top), ext) {
				if f.contains('/build/') {
					continue
				}
				mut src := os.read_file(f) or { panic(err) }
				for src.contains('/*') {
					src = src.all_before('/*') + src.all_after('/*').all_after('*/')
				}
				src = src.split_into_lines().map(it.all_before('//')).join('\n')
				mut i := 0
				for {
					at := src.index_after('_IRQHandler', i) or { break }
					mut b := at
					for b > 0 && is_ident(src[b - 1]) {
						b--
					}
					mut e := at + '_IRQHandler'.len
					i = e
					if e < src.len && is_ident(src[e]) {
						continue
					}
					out[src[b..e]] = f.all_after(repo + '/')
				}
			}
		}
	}
	assert 'FDCAN1_IT0_IRQHandler' in out && 'FDCAN3_IT0_IRQHandler' in out, 'handler scan found ${out.keys()}'
	return out
}

fn test_every_vector_table_covers_its_part() {
	handlers := code_handlers()
	mut all_irqns := map[string]bool{}
	for u in table_uses() {
		irqs := device_irqs(u.part)
		for _, name in irqs {
			all_irqns[name] = true
		}
		top := max_irq(irqs)
		at := '${u.table} (${u.board} ${u.list}, ${u.part})'
		path := os.join_path(repo, u.table)
		if u.table.ends_with('.S') {
			t := asm_table(path)
			assert t.len == 16 + top + 1, '${at}: ${t.len - 16} interrupt slots, the part defines IRQ0..IRQ${top}'
			for n in 0 .. top + 1 {
				e := t[16 + n]
				if e == asm_default {
					continue
				}
				name := irqs[n] or { '' }
				assert name != '', '${at}: IRQ${n} holds ${e}, the part defines no interrupt there'
				assert e == handler_of(name), '${at}: IRQ${n} (${name}) holds ${e}'
			}
			// every handler the code defines is reachable on each part that has its interrupt
			for h, file in handlers {
				for n, name in irqs {
					if handler_of(name) == h {
						assert t[16 + n] == h, '${at}: ${h} (${file}) is not at IRQ${n} — unreferenced, --gc-sections deletes it'
					}
				}
			}
			if 'FDCAN3_IT0_IRQn' !in irqs.values() {
				assert !t.any(it.contains('FDCAN3')), '${at}: names FDCAN3, which the part does not have'
			}
		} else {
			// the bare-metal table: every interrupt slot the default handler
			lines := c_irq_lines(path)
			assert u.part in lines, '${at}: no VECTOR_IRQS for ${u.part}'
			assert lines[u.part] == top + 1, '${at}: VECTOR_IRQS ${lines[u.part]}, the part defines IRQ0..IRQ${top}'
			// but for the interrupts the board names, each in the slot of the interrupt it is named for
			for n, h in bare_irqs(u.board) {
				name := irqs[n] or { '' }
				assert handler_of(name) == h, '${at}: BOARD_BARE_IRQS puts ${h} at IRQ${n}, which the part names "${name}"'
			}
		}
	}
	for h, file in handlers {
		assert h.trim_string_right('IRQHandler') + 'IRQn' in all_irqns, '${file}: ${h} names no interrupt of any built part'
	}
}

// the bare-metal table states a count for every part it lists, and each count is that part's
fn test_the_bare_table_counts_match_their_headers() {
	path := os.join_path(repo, 'boards', 'common', 'startup.c')
	src := os.read_file(path) or { panic(err) }
	assert src.contains('g_pfnVectors[16 + VECTOR_IRQS]')
	assert src.contains('[16 ... 16 + VECTOR_IRQS - 1] = Default_Handler')
	lines := c_irq_lines(path)
	assert lines.len >= 3, '${lines}'
	for part, n in lines {
		assert n == max_irq(device_irqs(part)) + 1, '${path}: VECTOR_IRQS ${n} for ${part}'
	}
}

// table_align: the alignment VTOR needs for a table — its size rounded up to a power of two
fn table_align(table string) u64 {
	bytes := u64(asm_table(os.join_path(repo, table)).len * 4)
	mut align := u64(1)
	for align < bytes {
		align <<= 1
	}
	return align
}

// VTOR ignores the low bits of the table address up to the table's size rounded to a power of
// two: a boot-chain app's table must sit on that boundary, or the core indexes the wrong words.
// The H72x table is 179 words -> 1 KiB. Both places the address is stated are checked: the
// bootmap.h contract and the `--defsym __flash_base__` an example actually links at.
fn test_app_vectors_fit_the_vtor_alignment() {
	threadx := table_uses().filter(it.list == 'BOARD_BSP_THREADX')
	mut checked := 0
	for u in threadx {
		bm := os.join_path(repo, 'boards', u.board, 'bootmap.h')
		if !os.is_file(bm) {
			continue
		}
		src := os.read_file(bm) or { panic(err) }
		if !src.contains('#define APP_BASE ') {
			continue // a flash map that names no boot chain yet (the journal alone)
		}
		mut base := u64(0)
		mut off := u64(0)
		for l in src.split_into_lines() {
			if l.starts_with('#define APP_BASE ') {
				base = l.fields()[2].trim_right('u').u64()
			} else if l.starts_with('#define APP_VECTORS ') {
				off = l.all_after('+').all_before(')').trim_space().trim_right('u').u64()
			}
		}
		assert base > 0 && off > 0, '${bm}: APP_BASE/APP_VECTORS not read'
		align := table_align(u.table)
		assert (base + off) % align == 0, '${bm}: APP_VECTORS 0x${(base + off).hex()} is not ${align}-byte aligned for ${u.table}'
		checked++
	}
	mks := os.walk_ext(os.join_path(repo, 'examples'), 'Makefile').filter(!it.contains('/build/'))
	for mk in mks {
		src := os.read_file(mk) or { panic(err) }
		if !src.contains('__flash_base__=') {
			continue
		}
		board := src.split_into_lines().filter(it.starts_with('BOARD ') || it.starts_with('BOARD:')).map(it.all_after('=').trim_space())
		assert board.len == 1, '${mk}: links at __flash_base__ but names ${board.len} BOARDs'
		uses := threadx.filter(it.board == board[0])
		assert uses.len == 1, '${mk}: no ThreadX vector table for board ${board[0]}'
		base := src.all_after('__flash_base__=').all_before(' ').all_before(',').u64()
		align := table_align(uses[0].table)
		assert base > 0 && base % align == 0, '${mk}: __flash_base__ 0x${base.hex()} is not ${align}-byte aligned for ${uses[0].table}'
		checked++
	}
	assert checked >= 5, 'checked only ${checked} boot-chain table addresses'
}

// every vector table in the tree is one a board.mk links, so none escapes the checks above
fn test_no_vector_table_outside_the_boards() {
	known := table_uses().map(it.table)
	for top in ['boards', 'examples'] {
		for ext in ['.c', '.S', '.s'] {
			for f in os.walk_ext(os.join_path(repo, top), ext) {
				rel := f.all_after(repo + '/')
				if rel.contains('/build/') || !has_table(f) {
					continue
				}
				assert rel in known, '${rel}: a vector table no board.mk links — this test cannot check it'
			}
		}
	}
}

// bootmap_defs: a bootmap.h's plain `#define NAME 0x...u` values.
fn bootmap_defs(path string) map[string]u64 {
	mut out := map[string]u64{}
	for l in (os.read_file(path) or { panic(err) }).split_into_lines() {
		f := l.fields()
		if f.len >= 3 && f[0] == '#define' && f[2].starts_with('0x') {
			out[f[1]] = f[2].trim_right('u').u64()
		}
	}
	return out
}

// JournalFlash: the flash a board's journal may lie in — from `first` to `end`, in erase units of
// `sector`.
struct JournalFlash {
	first  u64
	end    u64
	sector u64
}

// The NvM journal (boards/common/nvm_map.c) lives in two runs of whole flash sectors of the board,
// apart from each other and outside the boot and the application regions — so a download or
// `make flash` can never erase it, and the app can never be linked over it. Each board that names
// them is checked.
fn test_the_journal_lies_outside_the_boot_and_app_regions() {
	flash := {
		'h723':        JournalFlash{0x08000000, 0x08100000, 0x20000}
		'h735dk':      JournalFlash{0x08000000, 0x08100000, 0x20000}
		'h755zi':      JournalFlash{0x08000000, 0x08200000, 0x20000}
		// data flash, sixteen 8 KB sectors, less the first: the boot ROM looks for a boot header
		// at 0x10000000 (boards/s32k358frdm/bootmap.h)
		's32k358frdm': JournalFlash{0x10002000, 0x10020000, 0x2000}
		// memory QEMU calls code, in the journal driver's sectors (boards/sim_m7/flash_sim.c)
		'sim_m7':      JournalFlash{0, 0x00400000, 0x20000}
		// a file (boards/linux/board.c)
		'linux':       JournalFlash{0x50000000, 0x50010000, 0x2000}
	}
	mut checked := 0
	for board in os.ls(os.join_path(repo, 'boards')) or { panic(err) } {
		bm := os.join_path(repo, 'boards', board, 'bootmap.h')
		if !os.is_file(bm) {
			continue
		}
		d := bootmap_defs(bm)
		if 'NVM_A_ADDR' !in d {
			continue
		}
		f := flash[board] or { panic('${bm}: no flash known for ${board}') }
		size := d['NVM_SIZE']
		assert size > 0 && size % f.sector == 0, '${bm}: NVM_SIZE 0x${size.hex()} is not whole 0x${f.sector.hex()}-byte sectors'
		app_end := d['APP_BASE'] + d['APP_SIZE'] // 0 on a board with no boot chain yet
		for name in ['NVM_A_ADDR', 'NVM_B_ADDR'] {
			a := d[name]
			assert a % f.sector == 0, '${bm}: ${name} 0x${a.hex()} is not sector-aligned'
			assert a >= f.first && a + size <= f.end, '${bm}: ${name} 0x${a.hex()} lies outside the flash it may use (0x${f.first.hex()}..0x${f.end.hex()})'
			assert a + size <= d['BOOT_BASE'] || a >= app_end, '${bm}: ${name} 0x${a.hex()} overlaps the boot or the application region (0x${d['BOOT_BASE'].hex()}..0x${app_end.hex()})'
		}
		lo := if d['NVM_A_ADDR'] < d['NVM_B_ADDR'] { d['NVM_A_ADDR'] } else { d['NVM_B_ADDR'] }
		hi := if d['NVM_A_ADDR'] < d['NVM_B_ADDR'] { d['NVM_B_ADDR'] } else { d['NVM_A_ADDR'] }
		assert lo + size <= hi, '${bm}: the two journal halves overlap'
		checked++
	}
	assert checked >= 5, 'checked only ${checked} journal layouts'
}
