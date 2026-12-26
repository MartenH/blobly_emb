module uds

// The record of a [[did]] `can_errors = "<bus>"`: what the CAN driver counted on that bus since its
// channel was opened, which is since the start. Two counts, each a u32, big-endian:
//   bytes 0..3  the times received frames were lost because the controller's receive buffer was full,
//               each of them one frame or more (blob_can_rx_overruns, REQ-CAN-DRV-008)
//   bytes 4..7  the times the driver brought the controller back after bus-off
//               (blob_can_busoff_recoveries, REQ-CAN-DRV-009); 0 where the platform does that
// They are not the controller's own transmit and receive error counters (TEC, REC), which go up and
// down with the bus: these only go up.
pub const can_errors_len = 8

// set_can_errors writes the two counts into the record of DID row `i`. The thread that owns the bus's
// channel calls it once a pass.
pub fn (mut s Server) set_can_errors(i int, rx_overruns u32, busoff_recoveries u32) {
	for b in 0 .. 4 {
		shift := u32(24 - 8 * b)
		s.dids[i].data[b] = u8(rx_overruns >> shift)
		s.dids[i].data[4 + b] = u8(busoff_recoveries >> shift)
	}
}
