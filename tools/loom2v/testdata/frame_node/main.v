module main

import driver.can
import gen

fn main() {
	mut ch := can.Channel{}
	ch.open('scripted', false)
	gen.run(ch)
}
