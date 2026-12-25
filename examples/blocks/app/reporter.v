module app

import ports

// Reporter (FRONT): an ordinary FB. It passes on what the two services have done, every 10 ms.
pub struct Reporter {
pub mut:
	beat u16
}

pub fn (mut fb Reporter) on_10ms(inp ports.ReporterIn, mut out ports.ReporterOut) {
	fb.beat++
	out.blocks_sent.count = inp.pack_state.sent
	out.blocks_good.count = inp.check_state.good
	out.blocks_bad.count = at_most_255(inp.check_state.bad)
	out.pool_empty.count = at_most_255(inp.pack_state.refused)
	out.beat.count = fb.beat
}

fn at_most_255(n u16) u8 {
	return if n > 255 { u8(255) } else { u8(n) }
}
