module uds

// @verifies REQ-DIAG-130
// The record of a [[did]] can_errors: both counts whole and big-endian, in the row they are written
// to and no other, and answered by 0x22 as they stand then.

fn can_errors_read(mut s Server, did u16) []u8 {
	req := [u8(0x22), u8(did >> 8), u8(did)]
	mut resp := [64]u8{}
	n := s.handle(&req[0], req.len, &resp[0])
	mut out := []u8{}
	for i in 0 .. n {
		out << resp[i]
	}
	return out
}

fn test_the_counts_are_read_as_they_stand() {
	mut s := Server{}
	s.dids[0].id = 0x0122
	s.dids[0].len = can_errors_len
	s.dids[1].id = 0x0123
	s.dids[1].len = can_errors_len
	s.ndid = 2
	assert can_errors_read(mut s, 0x0122) == [u8(0x62), 0x01, 0x22, 0, 0, 0, 0, 0, 0, 0, 0]
	s.set_can_errors(1, 0x01020304, 0xFFFEFDFC)
	assert can_errors_read(mut s, 0x0122) == [u8(0x62), 0x01, 0x22, 0, 0, 0, 0, 0, 0, 0, 0]
	assert can_errors_read(mut s, 0x0123) == [u8(0x62), 0x01, 0x23, 1, 2, 3, 4, 0xFF, 0xFE, 0xFD,
		0xFC]
	s.set_can_errors(1, 0, 0x100)
	assert can_errors_read(mut s, 0x0123) == [u8(0x62), 0x01, 0x23, 0, 0, 0, 0, 0, 0, 1, 0]
}
