module app

import ports

// Reporter (FRONT): an ordinary FB. It passes on what the services have done and counts its own runs,
// which come every 10 ms however long a job takes or however many blocks are on their way.
pub struct Reporter {
pub mut:
	beat u16
}

pub fn (mut fb Reporter) on_10ms(inp ports.ReporterIn, mut out ports.ReporterOut) {
	fb.beat++
	out.beat.count = fb.beat
	out.jobs_done.count = inp.digest_state.jobs
	out.digest.value = inp.digest_state.digest
	out.idle_wakes.count = inp.digest_state.idle
	out.jobs_lost.count = inp.digest_state.lost
	out.blocks_sent.count = inp.pack_state.sent
	out.blocks_good.count = inp.check_state.good
	out.blocks_bad.count = at_most_255(inp.check_state.bad)
	out.pool_empty.count = at_most_255(inp.pack_state.refused)
}

fn at_most_255(n u16) u8 {
	return if n > 255 { u8(255) } else { u8(n) }
}
