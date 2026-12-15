module main

// CommPub: a node-internal signal a thread other than an FB's writes for the FBs of its core that
// read it — the comm thread [nm] or a [[nm_bus]]'s requesters or wakes, or [uds] engaged, two u32
// fields each; the screen a [display] writes, one u32 field.
struct CommPub {
	section string
	key     string
	name    string
	fields  int
	what    string
	by      string // the thread that writes it
}

const nm_req_fields = 'two u32 fields (node ids 0..31, then 32..63)'
const nm_wake_fields = "two u32 fields (the network's wakes, counted, then the latest one's active waker)"

const comm_writer = 'the comm thread'

// comm_pubs: the node's signals a thread other than an FB's writes for its FBs.
fn comm_pubs(m Model) []CommPub {
	mut r := []CommPub{}
	if m.nm.requesters != '' {
		r << CommPub{'nm', 'requesters', m.nm.requesters, 2, nm_req_fields, comm_writer}
	}
	if m.nm.wakes != '' {
		r << CommPub{'nm', 'wakes', m.nm.wakes, 2, nm_wake_fields, comm_writer}
	}
	for b in m.nm.buses {
		if b.requesters != '' {
			r << CommPub{'nm_bus "${b.bus}"', 'requesters', b.requesters, 2, nm_req_fields, comm_writer}
		}
		if b.wakes != '' {
			r << CommPub{'nm_bus "${b.bus}"', 'wakes', b.wakes, 2, nm_wake_fields, comm_writer}
		}
	}
	if m.uds.engaged != '' {
		r << CommPub{'uds', 'engaged', m.uds.engaged, 2, 'two u32 fields (the passes engaged, counted, then 1 while engaged)', comm_writer}
	}
	for w in m.display.writes {
		r << CommPub{'display', 'writes', w, 1, 'one u32 field', 'the screen'}
	}
	return r
}

// comm_pub_of: the signal such a thread writes named `name`, if it is one.
fn comm_pub_of(m Model, name string) ?CommPub {
	for p in comm_pubs(m) {
		if p.name == name {
			return p
		}
	}
	return none
}

// comm_pub_read: an FB's input from such a signal's cell `idx`, its fields from the cell's words.
fn comm_pub_read(si SigInfo, pb CommPub, idx int) []string {
	v := snake(pb.name)
	mut g := [
		'\tmut ${v}_a := u32(0)',
		'\tmut ${v}_b := u32(0)',
		'\tC.ioc_get(${idx}, &${v}_a, &${v}_b) // [${pb.section}] ${pb.key}',
	]
	for i, f in si.fields {
		g << '\tinp.${v}.${snake(f.name)} = ${v}_${if i == 0 { 'a' } else { 'b' }}'
	}
	return g
}

// comm_pub_refusal: why a signal such a thread writes cannot be (none when it can) — its source
// present, a node-internal signal of its fields that FBs of one thread on the writer's core read
// and none writes.
fn comm_pub_refusal(m Model, pb CommPub, fbs []FbRW, p PartMap) ?string {
	name := pb.name
	pre := 'loom2v: [${pb.section}] ${pb.key} "${name}"'
	if pb.section.starts_with('nm') && !m.nm.on {
		return '${pre} needs NM on — nothing publishes it otherwise'
	}
	if pb.section == 'uds' && m.isotp_conns.len == 0 {
		return '${pre} needs the diagnostic server ([isotp]) — nothing publishes it otherwise'
	}
	for o in comm_pubs(m) {
		if o.name == name && (o.section != pb.section || o.key != pb.key) {
			return '${pre} is also [${o.section}] ${o.key} — each needs a signal of its own'
		}
	}
	if m.display.writes.filter(it == name).len > 1 {
		return '${pre} twice'
	}
	si := m.sig_of[name] or { return '${pre} is not a signal of this node' }
	if !si.local || si.remote || si.persist != '' || si.fields.len != pb.fields
		|| si.fields.any(it.typ != 'u32') {
		return '${pre} must be a node-internal signal of ${pb.what}, not persisted'
	}
	mut read := false
	mut thr := ''
	for fb in fbs {
		if name in fb.writes {
			return '${pre} is written by FB "${fb.name}" — ${pb.by} writes it'
		}
		if name in fb.reads {
			if p.external[fb.part] or { false } {
				return '${pre} is read by FB "${fb.name}" on another core — only the core ${pb.by} is on reads it'
			}
			if read && thr != fb.thread {
				return '${pre} is read on threads "${thr}" and "${fb.thread}" — its cell has one reader context; read it on one thread'
			}
			read = true
			thr = fb.thread
		}
	}
	if !read {
		return '${pre} is read by no FB'
	}
	return none
}
