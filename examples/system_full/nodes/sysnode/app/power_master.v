module app

import ecu.power
import sig
import ports

const power_tick_ms = u32(20)

// the node's CAN networks as its NM demand numbers them: compute is [nm]'s, edge the first [[nm_bus]]'s
const net_compute = u32(1)
const net_edge = u32(2)

// the connected unit's NM node id (system.toml node "tcu"): while it requests compute, the remote
// reason holds
const remote_nid = u32(0x14)

// this node's NM node id (system.toml node "sysnode"): the waker of a network it woke
const own_nid = u32(0x11)

// PowerMaster: the car's power mode (docs/vehicle-power.md), decided by ecu/power and sent, with
// the reasons held, on compute as PowerMode and on edge as PowerModeE; what the master asks of its
// networks, NmDemand, which the node's NM reads; and both, with the compute nodes requesting
// compute, as PowerStatus on tel. Its clock is its own activations, one per
// 20 ms. Its inputs are the bench stand-in's requests, PowerInput, the compute nodes that
// request the network, NmHeard, and the passes its diagnostic server has been engaged, DiagEngaged.
// From its networks' wakes, NmWoke and NmWokeE, it keeps the wake record, WakeRecord.
pub struct PowerMaster {
pub mut:
	m       power.Master
	bench   power.StandIn
	now     u32
	engaged u32 // DiagEngaged as last read
	wakes   [2]u32 // each network's wake count as last read
	woke    u32 // the networks whose count moved at the last activation, recorded at this one
	log     power.WakeLog
}

pub fn (mut fb PowerMaster) on_20ms(inp ports.PowerMasterIn, mut out ports.PowerMasterOut) {
	fb.now += power_tick_ms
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
		every:    net_compute | net_edge
		charging: net_compute // domain's
		wake_ms:  1000
	})
	fb.record(inp, seen.reasons)
	out.wake_record = sig.WakeRecord{
		last: fb.log.word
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
	}
}

// record notes the wakes seen at the last activation, now that every cell of their comm pass has
// been read, a record per source and waker; then the networks whose count moved since.
fn (mut fb PowerMaster) record(inp ports.PowerMasterIn, reasons u32) {
	nets := [net_compute, net_edge]!
	wakers := [inp.nm_woke.waker, inp.nm_woke_e.waker]!
	counts := [inp.nm_woke.count, inp.nm_woke_e.count]!
	mut done := u32(0)
	for i in 0 .. 2 {
		if fb.woke & nets[i] == 0 || done & nets[i] != 0 {
			continue
		}
		w := wakers[i]
		src := fb.m.woke_for(w == own_nid, w == remote_nid, reasons)
		mut with := nets[i]
		for j in i + 1 .. 2 {
			if fb.woke & nets[j] != 0 && wakers[j] == w {
				with |= nets[j]
			}
		}
		fb.log.note(with, src, w)
		done |= with
	}
	fb.woke = 0
	for i in 0 .. 2 {
		if counts[i] != fb.wakes[i] {
			fb.woke |= nets[i]
			fb.wakes[i] = counts[i]
		}
	}
}
