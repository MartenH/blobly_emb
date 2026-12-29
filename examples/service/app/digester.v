module app

import ports

// Digester (WORK): a service. The platform calls on_wake when a Job arrives, once for each, and after
// wait_ms without one. It may take as long as it needs: Reporter's thread is not this one.
pub struct Digester {
pub mut:
	jobs   u16
	digest u16
	idle   u8
	lost   u32
	block  [1024]u8
}

pub fn (mut s Digester) on_wake(inp ports.DigesterIn, mut out ports.DigesterOut) {
	if inp.job_new {
		s.lost += inp.job_lost
		s.run(inp.job.kib)
		s.jobs++
	} else {
		s.idle++ // nothing came for wait_ms
	}
	out.digest_state.jobs = s.jobs
	out.digest_state.digest = s.digest
	out.digest_state.idle = s.idle
	out.digest_state.lost = u8(if s.lost > 255 { u32(255) } else { s.lost })
}

// run digests `kib` blocks, each made from its number (FNV-1a, folded to 16 bits)
fn (mut s Digester) run(kib u16) {
	mut h := u32(0x811c9dc5)
	for n in u16(0) .. kib {
		for i in 0 .. s.block.len {
			s.block[i] = u8(u32(n) + u32(i))
		}
		for b in s.block {
			h = (h ^ u32(b)) * 0x01000193
		}
	}
	s.digest = u16(h >> 16) ^ u16(h)
}
