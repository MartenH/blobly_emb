module app

import ecu.power
import sig
import ports

const power_tick_ms = u32(20)

// the node's CAN networks as its NM demand numbers them: can_net is [nm]'s, canfd_net the first [[nm_bus]]'s
const net_can = u32(1)
const net_canfd = u32(2)

// the connected unit's NM node id (system.toml node "mp257_node"): while it requests can_net, the remote
// reason holds
const remote_nid = u32(0x14)

// PowerMaster: the car's power mode (docs/vehicle-power.md), decided by ecu/power and sent, with
// the reasons held, on can_net as PowerMode and on canfd_net as PowerModeE; what the master asks of its
// networks, NmDemand, which the node's NM reads; and both, with the can_net nodes requesting
// can_net, as PowerStatus on eth_net. Its clock is its own activations, one per
// 20 ms. Its inputs are the bench stand-in's requests, PowerInput, the screen's Start and Stop,
// PowerButton, which the stand-in takes as the requests that reach the press one step at a time,
// the can_net nodes that request the network, NmHeard, and the passes its diagnostic server has
// been engaged, DiagEngaged. What it kept before a reset, PowerKept, is where it starts.
// From its networks' wakes, NmWoke and NmWokeE, it keeps the wake record, WakeRecord.
// It names the nodes still requesting a network it released, Keepers and KeepersE.
pub struct PowerMaster {
pub mut:
	m       power.Master
	bench   power.StandIn
	button  power.Button
	now     u32
	engaged u32 // DiagEngaged as last read
	asked   u32 // the networks the last activation's demand requested
	wakes   power.WakeTaker
	keepers power.Keepers
}

pub fn (mut fb PowerMaster) on_20ms(inp ports.PowerMasterIn, mut out ports.PowerMasterOut) {
	fb.now += power_tick_ms
	fb.m.resume(fb.now, inp.power_kept.word, mut fb.bench)
	if r := fb.button.next(inp.power_button.request, fb.m.mode) {
		fb.bench.request(u32(r))
	}
	bench := fb.bench.take(inp.power_input.request)
	remote := if inp.nm_heard.lo & (u32(1) << remote_nid) != 0 { power.reason_remote } else { u32(0) }
	// engaged now, or since the last activation however briefly (the count moved)
	diag := if inp.diag_engaged.now != 0 || inp.diag_engaged.passes != fb.engaged {
		power.reason_diagnostics
	} else {
		u32(0)
	}
	fb.engaged = inp.diag_engaged.passes
	seen := power.Inputs{
		...bench
		reasons: bench.reasons | remote | diag
	}
	mode := fb.m.step(fb.now, seen, power.Timing{
		comfort_ms:   60000
		after_run_ms: 5000
	})
	ask := fb.m.demand(fb.now, seen.reasons, power.Nets{
		every:    net_can | net_canfd
		charging: net_can // h755_node's
		wake_ms:  1000
	})
	// a wake seen now was made by what the comm thread read of the last demand
	asked := fb.asked | ask.request
	fb.asked = ask.request
	fb.wakes.take(fb.now, [
		power.WakeSeen{inp.nm_woke.count, inp.nm_woke.waker, fb.m.own_source(asked & net_can != 0, seen.reasons)},
		power.WakeSeen{inp.nm_woke_e.count, inp.nm_woke_e.waker, fb.m.own_source(asked & net_canfd != 0, seen.reasons)},
		power.WakeSeen{},
		power.WakeSeen{},
	]!, remote_nid)
	// what a held reason's own nodes request (table C): can_net for every reason (h755_node charging,
	// the connected unit, the diagnostic hold), canfd_net too for diagnostics (the routed hold)
	mut held := if seen.reasons != 0 { net_can } else { u32(0) }
	if seen.reasons & power.reason_diagnostics != 0 {
		held |= net_canfd
	}
	fb.keepers.note(fb.now, ask.request | ask.keep | held, [
		u64(inp.nm_heard.lo) | u64(inp.nm_heard.hi) << 32,
		u64(inp.nm_heard_e.lo) | u64(inp.nm_heard_e.hi) << 32,
		u64(0),
		u64(0),
	]!, [sig.nm_sleep_ms[0], sig.nm_sleep_ms[1], u32(0), 0]!)
	out.keepers = sig.Keepers{
		nodes: fb.keepers.named[0]
	}
	out.keepers_e = sig.KeepersE{
		nodes: fb.keepers.named[1]
	}
	out.wake_record = sig.WakeRecord{
		last: fb.wakes.log.word
	}
	out.power_kept = sig.PowerKept{
		word: power.keep_word(mode, fb.bench)
	}
	out.power_ready = sig.PowerReady{
		ready: power.ready(mode)
	}
	out.power_mode = sig.PowerMode{
		state: power.word(mode, seen.reasons)
	}
	out.power_mode_e = sig.PowerModeE{
		state: power.word(mode, seen.reasons)
	}
	out.nm_demand = sig.NmDemand{
		request: ask.request
		keep:    ask.keep
	}
	out.power_status = sig.PowerStatus{
		mode:    u8(mode)
		reasons: u8(seen.reasons)
		demand:  u8(ask.request)
		keep:    u8(ask.keep)
		compute: inp.nm_heard.lo
		edge:    inp.nm_heard_e.lo
		wake:    u16(fb.wakes.log.word >> 48) // the newest record
	}
}
