module app

import ports

// Reporter (FRONT): an ordinary FB. It passes on what the service has done and counts its own runs,
// which come every 10 ms however long a job takes.
pub struct Reporter {
pub mut:
	beat u16
}

pub fn (mut fb Reporter) on_10ms(inp ports.ReporterIn, mut out ports.ReporterOut) {
	fb.beat++
	out.jobs_done.count = inp.digest_state.jobs
	out.digest.value = inp.digest_state.digest
	out.idle_wakes.count = inp.digest_state.idle
	out.jobs_lost.count = inp.digest_state.lost
	out.beat.count = fb.beat
}
