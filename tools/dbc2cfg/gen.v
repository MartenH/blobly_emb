// dbc2cfg — BUILD-TIME tool (heap is fine here). Writes a DBC's codec (tools/dbccodec) as a node's
// gen/dbc_gen.v.
//
//   v -path "@vlib|@vmodules|tools" run tools/dbc2cfg/gen.v <dbc> <out.v>
module main

import os
import tools.dbccodec

fn main() {
	args := os.args
	if args.len < 3 {
		eprintln('usage: dbc2cfg <dbc_path> <out.v>')
		exit(2)
	}
	c := dbccodec.of(args[1]) or { panic('dbc2cfg: ${err}') }
	os.write_file(args[2], c.text) or { panic('write: ${err}') }
	eprintln('dbc2cfg: ${c.messages} messages, ${c.signals} signals -> ${args[2]}')
}
