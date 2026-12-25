module main

// Platform entry, UDP tx rung (docs/someip.md): open the node's static UDP
// endpoint on loopback and hand off to gen.run — the generated eth comm
// thread packs the derived layouts, wraps them in SOME/IP notification
// headers, and sends them to the configured peer (someip_peer_ip/port).
// Listen on the peer side to watch the events:  nc -ul 30491 | xxd
// The first argument is the address the endpoint binds: interop/interop.py runs the image on
// 127.0.0.2, because vsomeip takes no service offered from its own address.
import os
import gen
import driver.eth

fn main() {
	println('host_someip: eth0 SOME/IP service 0x${gen.someip_service:04X} v${gen.someip_version} — events to peer :${gen.someip_peer_port}')
	addr := if os.args.len > 1 { os.args[1] } else { '127.0.0.1' }
	mut sock := eth.Socket{}
	if !sock.open(addr, gen.someip_port) {
		eprintln('failed to bind ${addr}:${gen.someip_port}')
		return
	}
	gen.run(sock)
}
