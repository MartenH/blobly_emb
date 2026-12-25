module main

import toml
import tools.ecumodel

// The stacks of the target's threads whose frames grow with the node (docs/multicore-perf.md "What a
// signal costs in RAM"). The application side of a handler's call holds a copy of its In port, the comm
// thread's send function the structs of the signals its frame carries; the number of signals has no limit,
// so a fixed stack would be overflowed by a large node with nothing said. Each is the size the committed
// nodes run with until the signals need more than the room it has for them. The bytes per signal are what
// arm-none-eabi-gcc -Os -fstack-usage gives the generated code, rounded up; a frame is bounded, not
// predicted.

// what every thread's stack is given beside its own need: the guard under it, which nothing may write, and
// what aligning the guard can lose (boards/common/mpu.h MPU_GUARD_ROOM)
const stack_guard_room = 256

// stack_global: a thread's stack of `need` bytes as a line of the glue's __global block
fn stack_global(name string, need int) string {
	return '\tg_${name}_stack [${need + stack_guard_room}]u8'
}

// what a stack of the usual size already has room for
const fb_stack_ports = 512
const fb_stack_bytes_least = 4096
const comm_stack_frame = 512

// stack_round: up to a whole 256 bytes
fn stack_round(n int) int {
	return (n + 255) / 256 * 256
}

fn stack_over(need int, room int) int {
	return if need > room { stack_round(need - room) } else { 0 }
}

// signal_stack_bytes: a signal's struct as a port field, or the most one can be where its fields are not
// the config's
fn signal_stack_bytes(m Model, name string) int {
	si := m.sig_of[name] or { return ecumodel.signal_max }
	if si.fields.len == 0 {
		return ecumodel.signal_max
	}
	return ecumodel.signal_struct_size(si.fields.map(it.typ))
}

// fb_stack_bytes: the stack of a partition's thread, by the handler that reads the most (handlers run one
// after another, never nested). The ports themselves are in the thread's application memory (gen_app.v):
// a signal read costs the copy the FB is handed and the words it is read into, two or, from the owner's
// image, up to three (gen_xdown.v xreader_local). One written costs nothing, or the words it is packed
// into on its way to the owner's image (up_pub_lines).
fn fb_stack_bytes(m Model, part string, thr string) int {
	threads := m.part.threads_of[part] or { [''] }
	sat := m.view != '' || (m.part.external[part] or { false })
	read_words := if sat { 3 } else { 2 }
	mut most := 0
	for c in m.part.by_part[part] or { [] } {
		cm := c.as_map()
		cname := (cm['name'] or { continue }).string()
		if (m.part.fb_thread[cname] or { threads[0] }) != thr {
			continue
		}
		for h in (cm['handler'] or { continue }).array() {
			hm := h.as_map()
			mut need := 0
			if reads := hm['reads'] {
				mut frames := []string{} // a frame read as one value is on the stack whole
				for r in reads.array() {
					need += signal_stack_bytes(m, r.string()) + 4 * read_words
					g := rx_group_read(m, r.string(), cname, if sat { part } else { '' }) or { continue }
					if g.name !in frames {
						frames << g.name
						need += ecumodel.signal_struct_size(g.si.fields.map(it.typ))
					}
				}
			}
			if sat {
				for w in (hm['writes'] or { toml.Any([]toml.Any{}) }).array() {
					if w.string() in m.xcore_xw_off {
						need += 4 * sig_lanes(m.sig_of[w.string()] or { continue })
					}
				}
			}
			if need > most {
				most = need
			}
		}
	}
	return fb_stack_bytes_least + stack_over(most, fb_stack_ports)
}

// what an application stack has beside a large In port: the FB's own frames, and what an interrupt (104
// bytes) and a thread switch (100) push there
const app_stack_bytes_least = 1024
const app_stack_ports = 256

// app_stack_bytes: the stack a thread's handlers run on (gen_app.v), 0 where they run on the thread's own.
// The call hands an FB a copy of its In port. What an FB itself needs is the application's to say:
// [[partition.thread]] stack, or for a service its own `stack`, to which its ports add.
fn app_stack_bytes(m Model, part string, thr string) int {
	if !app_protected(m, part) {
		return 0
	}
	if stated := m.part.app_stack[thr] {
		return stated
	}
	mut most := 0
	for cm in app_fbs(m, part, m.part.by_part[part] or { [] }, thr) {
		for hm in fb_handlers(cm) {
			mut need := 0
			for r in (hm['reads'] or { toml.Any([]toml.Any{}) }).array() {
				need += signal_stack_bytes(m, r.string())
			}
			most = int_max(most, need)
		}
	}
	least := if s := service_on(m, thr) { s.stack } else { app_stack_bytes_least }
	return least + stack_over(most, app_stack_ports)
}

// comm_stack_bytes: `base` (what the modules it hosts need) and the frame with the most signals. Each
// sent frame has a function of its own (gen_tx.v), called one after another: per signal its struct,
// the words it is read into and a copy. What outlives the call is in bss (Comm_state). A received
// frame is decoded in the thread's own body, so the largest of those is under the sending too.
fn comm_stack_bytes(m Model, base int) int {
	mut need := map[string]int{}
	mut most := 0
	mut most_rx := 0
	for name in m.sig_names {
		si := m.sig_of[name] or { continue }
		if m.view != '' && !m.bus_here(si.bus) {
			continue
		}
		if si.external && (m.eth == '' || si.bus != m.eth) {
			key := '${si.bus}/${si.dbc_msg}'
			need[key] += 2 * signal_stack_bytes(m, name) + 16
			if si.rx {
				most_rx = int_max(most_rx, need[key])
			} else {
				most = int_max(most, need[key])
			}
		}
	}
	for g in m.rx_groups {
		if m.view != '' && g.down {
			continue
		}
		// the frame as each reader's one value (gen_frame.v), beside the signals it is filled from
		need['${g.bus}/${g.msg}'] += ecumodel.signal_struct_size(g.si.fields.map(it.typ))
		most_rx = int_max(most_rx, need['${g.bus}/${g.msg}'])
	}
	return base + stack_over(most + most_rx, comm_stack_frame)
}

// eth_stack_bytes: the eth thread's own frame (the RPC response) and the NetX and driver calls under it.
// Its events add nothing: their datagrams, signals and state are in bss (gen_event.v).
const eth_stack_bytes = 4096
