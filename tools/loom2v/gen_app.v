module main

import toml
import tools.ecumodel

// Application memory (docs/memory-protection.md "Application memory"): what the FBs of one application
// thread may write is one global, `g_appmem_<thread>` — each FB's own state, the inputs and outputs of
// the handler that is running, and which pool ends a service holds. Everything the platform keeps for that
// thread (local signal cells, fault debouncers, the pool ends themselves) stays in its state struct, which
// no FB is handed.
//
// The generated wrapper `handler_...` fills the inputs, calls the FB through one gate, loom.app_call, and
// publishes the outputs. `app_...` is the application's side of that call: it names nothing but the
// thread's application memory. The same lines run on the PC, bare metal and ThreadX.
//
// On a target gen/app_mem.ld places each of these globals in an area of its own that one region of the
// memory protection unit covers exactly. On a ThreadX target the application's side runs without privileges
// (boards/common/app_call.c), on a stack at the low end of that area, unless its partition says
// `trusted = true`.

// app_owner: the thread in the names of its application memory, as in its scheduler's and its state's
fn app_owner(part string, thr string, multi bool, image_part string) string {
	return if multi || image_part != '' { thr } else { part }
}

// app_handler: a handler in the names of its thread's application memory
fn app_handler(cname string, hname string) string {
	return '${snake(cname)}_${hname}'
}

// app_areas: the threads with application memory in this image, `image_part` '' for the owner's
fn app_areas(m Model, image_part string) []string {
	mut areas := []string{}
	for part, clist in m.part.by_part {
		if (image_part == '' && m.part.external[part]) || (image_part != '' && part != image_part) {
			continue
		}
		threads := m.part.threads_of[part] or { [''] }
		for thr in threads {
			if app_fbs(m, part, clist, thr).len > 0 {
				areas << app_owner(part, thr, threads.len > 1, image_part)
			}
		}
	}
	return areas
}

// app_trusted: this partition's handlers may reach everything
fn app_trusted(m Model, part string) bool {
	return m.part.trusted[part] or { false }
}

// app_protected: this partition's handlers run without privileges
fn app_protected(m Model, part string) bool {
	return m.target.threadx && !app_trusted(m, part)
}

// app_shut: app_areas's threads whose handlers run without privileges
fn app_shut(m Model, image_part string) []string {
	mut shut := []string{}
	for part, clist in m.part.by_part {
		if (image_part == '' && m.part.external[part]) || (image_part != '' && part != image_part) {
			continue
		}
		threads := m.part.threads_of[part] or { [''] }
		for thr in threads {
			if app_protected(m, part) && app_fbs(m, part, clist, thr).len > 0 {
				shut << app_owner(part, thr, threads.len > 1, image_part)
			}
		}
	}
	return shut
}

// app_bind_decls: boards/common/app_call.c, and the record of each thread's application memory, which only
// the platform writes (boards/common/mpu.h struct app_area)
fn app_bind_decls(m Model, image_part string) []string {
	shut := app_shut(m, image_part)
	if shut.len == 0 {
		return []string{}
	}
	mut out := ['fn C.app_bind(voidptr, voidptr, u32, u32) // this thread\'s application memory: record, address, bytes, stack bytes']
	out << thread_globals(shut.map('g_apparea_${it} [4]u32'))
	return out
}

// app_bind_line: at a thread's entry, before its first FB
fn app_bind_line(own string, stack int) string {
	return '\tC.app_bind(&g_apparea_${own}, &g_appmem_${own}, u32(sizeof(App_${own})), ${stack}) // what its FBs may write'
}

// app_fbs: the FBs a partition's thread runs
fn app_fbs(m Model, part string, clist []toml.Any, thr string) []map[string]toml.Any {
	threads := m.part.threads_of[part] or { [''] }
	return clist.map(it.as_map()).filter((m.part.fb_thread[fb_name(it)] or { threads[0] }) == thr)
}

fn fb_name(cm map[string]toml.Any) string {
	return (cm['name'] or { toml.Any('') }).string()
}

fn fb_handlers(cm map[string]toml.Any) []map[string]toml.Any {
	return (cm['handler'] or { toml.Any([]toml.Any{}) }).array().map(it.as_map())
}

// struct_lines: a generated struct of mutable fields, or the empty struct
fn struct_lines(name string, fields []string) []string {
	if fields.len == 0 {
		return ['struct ${name} {}']
	}
	mut out := ['struct ${name} {', 'mut:']
	out << fields
	out << '}'
	return out
}

// app_memory_lines: a thread's application memory. Its handlers run one after another, so their ports
// share one place, as they shared the thread's stack. `stack` bytes at its low end are the stack they run
// on: one that grows too far leaves the area, which is a violation, and overwrites nothing. `pools` are the
// fields that say which pool ends a service holds (bulk_app_fields).
fn app_memory_lines(own string, fbs []map[string]toml.Any, stack int, pools []string) []string {
	if fbs.len == 0 {
		return []string{}
	}
	mut state := []string{}
	if stack > 0 {
		state << '\tstack [${stack / 8}]u64 // its handlers run on it, and nothing else is below it in the area'
	}
	mut ports := []string{}
	mut out := []string{}
	for cm in fbs {
		cname := fb_name(cm)
		state << '\t${snake(cname)} app.${cname}'
		for hm in fb_handlers(cm) {
			h := app_handler(cname, fb_name(hm))
			pbase := ecumodel.handler_ports(cname, hm)
			ports << '\t${h} Ports_${h}'
			out << ''
			out << struct_lines('Ports_${h}', ['\tinp  ports.${pbase}In', '\toutp ports.${pbase}Out'])
		}
	}
	if ports.len > 0 {
		out << ['', 'union Ports_${own} {', 'mut:']
		out << ports
		out << '}'
		state << '\tports Ports_${own} // of the handler that is running'
	}
	state << pools
	out << ''
	out << '// App_${own}: what the application code on this thread may write (docs/memory-protection.md)'
	out << struct_lines('App_${own}', state)
	out << ''
	out << thread_globals(['g_appmem_${own} App_${own} // bss; its FBs\' field defaults are set at thread entry'])
	return out
}

// app_init_line: an FB's field defaults, at its thread's entry
fn app_init_line(own string, cname string) string {
	return '\tg_appmem_${own}.${snake(cname)} = app.${cname}{} // its field defaults: bss is all zero'
}

// reg_slots: how many handlers a thread's entry lines register, which its scheduler's tables are sized to
fn reg_slots(entry []string) int {
	return entry.filter(it.starts_with('\tsched.')).len
}

// app_entry_lines: the application's side of a handler's call. `extra` is what a service's on_wake takes
// beside its ports, also of the thread's application memory.
fn app_entry_lines(own string, cname string, hname string, extra string) []string {
	h := app_handler(cname, hname)
	return ['', 'fn app_${own}_${h}() {', '\tunsafe {', '\t\tmut p := &g_appmem_${own}.ports.${h}',
		'\t\tg_appmem_${own}.${snake(cname)}.${hname}(p.inp, mut p.outp${extra})', '\t}', '}']
}

// drop_unused_local: takes `mut <name> := ...` out of the function that starts at lines[start], where no
// other line of it names it
fn drop_unused_local(mut lines []string, start int, name string) {
	mut decl := -1
	for i in start .. lines.len {
		if lines[i].starts_with('\tmut ${name} := ') {
			decl = i
		} else if refs_word(lines[i], name) {
			return
		}
	}
	if decl >= 0 {
		lines.delete(decl)
	}
}

// refs_word: `line` holds `name` as a word of its own, not after a dot
fn refs_word(line string, name string) bool {
	mut from := 0
	for {
		i := line.index_after(name, from) or { return false }
		before := if i == 0 { u8(` `) } else { line[i - 1] }
		after := if i + name.len == line.len { u8(` `) } else { line[i + name.len] }
		if !word_char(before) && before != `.` && !word_char(after) {
			return true
		}
		from = i + 1
	}
	return false
}

fn word_char(c u8) bool {
	return c.is_alnum() || c == `_`
}

// app_mem_ld: gen/app_mem.ld, which the board's linker script includes ahead of .bss. One output section a
// thread, at a multiple of the power of two that holds it and padded to a whole eighth of that: a region
// of the memory protection unit is a power of two, and each eighth of one can be left out. So no other
// global lies inside what the region opens. 256 bytes is the smallest region that has eighths. KEEP: FBs
// with no fields and no signals make a global of no bytes that nothing refers to, and its area is empty.
//
// Below an area in `shut` there are app_mem_gap unused bytes: what is saved under the thread's stack pointer
// with privileges lands below the area where the application's stack is full. That is the kernel's save of
// a stopped thread (100 bytes), and for the few instructions either side of a system call an interrupt's
// frame above it (108), less the 32 bytes the system call itself pushed there as the application.
const app_mem_gap = 192

fn app_mem_ld(areas []string, shut []string) []string {
	mut out := ['/* generated by loom2v from ecu.toml — do not edit',
		'   the memory application code may write, one area a thread (docs/memory-protection.md) */']
	for a in areas {
		s := '.app_${a}'
		at := '__app_${a}_start__'
		sym := 'gen__g_appmem_${a}'
		from := if a in shut { '. + ${app_mem_gap}, ' } else { '' }
		out << '${s} ALIGN(${from}MAX(256, 1 << LOG2CEIL(SIZEOF(${s})))) (NOLOAD) :'
		out << '{'
		out << '\t${at} = .;'
		out << '\tKEEP(*(.bss.${sym}))'
		out << '\t. = ALIGN(MAX(256, 1 << LOG2CEIL(. - ${at})) / 8);'
		out << '\t__app_${a}_end__ = .;'
		out << '} > RAM'
		out << 'ASSERT(${sym} == ${at}, "app_mem.ld: g_appmem_${a} is not in its own area")'
	}
	return out
}
