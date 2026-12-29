module ecu

// The lifecycle link — what carries the manager's Command to every participant and each
// participant's Ack back. A board supplies the cells: one command cell the manager alone
// writes, and one acknowledgement cell per core that core alone writes (on the H755, xioc_n
// channels in the shared window, boards/common/xcore_map.h). What crosses a cell is the value as u32 lanes,
// encoded here so both ends compile one rule. MemLink is the in-process link, for cores that
// share an address space (the host's partitions; today its tests drive the coordinator over it —
// a generated image's own core takes the command directly).
import sync.stdatomic as _

pub const command_lanes = 4
pub const ack_lanes = 3

// lanes: the command as its cell carries it — boot, wake, seq, mode.
pub fn (c Command) lanes() [command_lanes]u32 {
	return [c.ident.boot, c.ident.wake, c.seq, u32(c.mode)]!
}

fn mode_of(v u32) ?Mode {
	return match v {
		0 { Mode.startup }
		1 { Mode.run }
		2 { Mode.prepare_sleep }
		3 { Mode.sleep }
		4 { Mode.shutdown }
		else { none }
	}
}

// command_of reads a command from its lanes: none for seq 0 (a cell that commands nothing —
// never written, or retracted) or a mode no Mode names.
pub fn command_of(l [command_lanes]u32) ?Command {
	if l[2] == 0 {
		return none
	}
	m := mode_of(l[3])?
	return Command{
		ident: Ident{
			boot: l[0]
			wake: l[1]
		}
		seq:   l[2]
		mode:  m
	}
}

// lanes: the acknowledgement as its core's cell carries it — boot, wake, seq. The core is the
// cell's.
pub fn (a Ack) lanes() [ack_lanes]u32 {
	return [a.ident.boot, a.ident.wake, a.seq]!
}

// ack_of reads core `core`'s acknowledgement from its cell's lanes: none for seq 0, which
// acknowledges nothing.
pub fn ack_of(core int, l [ack_lanes]u32) ?Ack {
	if l[2] == 0 {
		return none
	}
	return Ack{
		core:  core
		ident: Ident{
			boot: l[0]
			wake: l[1]
		}
		seq:   l[2]
	}
}

// LinkCell is one single-writer cell of the in-process link: a sequence lock over the lanes.
// The writer makes `seq` odd, stores the lanes and makes it even again; a reader takes the lanes
// only between two equal even reads of `seq`. Every access is atomic, so a reader on another
// thread never takes a half-written value.
struct LinkCell {
mut:
	seq   u32
	lanes [command_lanes]u32
}

fn (mut c LinkCell) put(l [command_lanes]u32) {
	s := C.atomic_load_u32(voidptr(&c.seq))
	C.atomic_store_u32(voidptr(&c.seq), s + 1)
	for i in 0 .. command_lanes {
		C.atomic_store_u32(voidptr(&c.lanes[i]), l[i])
	}
	// even again, and never 0, which is 'nothing put' — after 2^31 puts it wraps to 2
	next := if s + 2 == 0 { u32(2) } else { s + 2 }
	C.atomic_store_u32(voidptr(&c.seq), next)
}

// get: the lanes last put, or none while nothing was put or a put is under way (the caller
// reads again on its next pass).
fn (c &LinkCell) get() ?[command_lanes]u32 {
	s := C.atomic_load_u32(voidptr(&c.seq))
	if s == 0 || s & 1 == 1 {
		return none
	}
	mut l := [command_lanes]u32{}
	for i in 0 .. command_lanes {
		l[i] = C.atomic_load_u32(voidptr(&c.lanes[i]))
	}
	if C.atomic_load_u32(voidptr(&c.seq)) != s {
		return none
	}
	return l
}

// MemLink is the in-process link: the command cell the manager writes and an acknowledgement
// cell per core. Each cell has one writer; any thread may read.
pub struct MemLink {
mut:
	cmd  LinkCell
	acks [max_cores]LinkCell
}

// publish puts the command for every participant to read (the manager only).
pub fn (mut k MemLink) publish(c Command) {
	k.cmd.put(c.lanes())
}

// command is the command last published, none before the first.
pub fn (k &MemLink) command() ?Command {
	return command_of(k.cmd.get()?)
}

// acknowledge puts core `a.core`'s acknowledgement (that core only); a core outside the link
// is ignored.
pub fn (mut k MemLink) acknowledge(a Ack) {
	if a.core < 0 || a.core >= max_cores {
		return
	}
	l := a.lanes()
	k.acks[a.core].put([l[0], l[1], l[2], u32(0)]!)
}

// ack is core `core`'s last acknowledgement, none before its first.
pub fn (k &MemLink) ack(core int) ?Ack {
	if core < 0 || core >= max_cores {
		return none
	}
	l := k.acks[core].get()?
	return ack_of(core, [l[0], l[1], l[2]]!)
}
