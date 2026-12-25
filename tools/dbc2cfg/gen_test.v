module main

import os
import tools.sysmodel
import tools.candb
import tools.dbccodec

// A DBC may spell its names however its owner likes; what dbc2cfg refuses is two of them emitting
// one generated identifier.
fn test_name_errors_refuse_a_generated_identifier_twice() {
	db := candb.parse_dbc('VERSION ""
BO_ 256 ABSStatus: 8 ECU
 SG_ Active : 0|1@1+ (1,0) [0|1] "" ECU
BO_ 257 AbsStatus: 8 ECU
 SG_ On : 0|1@1+ (1,0) [0|1] "" ECU
BO_ 258 A_B: 8 ECU
 SG_ C : 0|1@1+ (1,0) [0|1] "" ECU
BO_ 259 A: 8 ECU
 SG_ B_C : 0|1@1+ (1,0) [0|1] "" ECU
 SG_ Speed_Kph : 8|8@1+ (1,0) [0|255] "" ECU
') or {
		panic(err)
	}
	errs := dbccodec.name_errors(db)
	assert errs.any(it == 'frame "AbsStatus" collides with "ABSStatus": both generate `abs_status`'), errs.str()
	assert errs.any(it == 'frame signal "A.B_C" collides with "A_B.C": both generate `a_b_c`'), errs.str()
	assert errs.len == 2, errs.str()
}

// @verifies REQ-COM-001 REQ-COM-002 REQ-COM-010
// (REQ-COM-002's bits no signal covers are pdu_init_test.v's, REQ-COM-011)
// The generated code itself: dbc2cfg's output for one DBC, compiled with a test beside it that sets
// values in and beyond each signal's range and reads the raw bits back — the bits on the wire.
fn test_generated_set_saturates_and_reports_it() {
	tmp := os.join_path(os.vtmp_dir(), 'dbc2cfg_sat_${os.getpid()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	dbc := os.join_path(tmp, 'bus.dbc')
	os.write_file(dbc, 'VERSION ""
BO_ 256 Frame: 8 ECU
 SG_ Pct : 0|8@1+ (1,0) [0|100] "%" ECU
 SG_ Temp : 8|8@1+ (0.5,-40) [-40|87.5] "C" ECU
 SG_ Torque : 16|16@1- (0.1,0) [-3276.8|3276.7] "Nm" ECU
 SG_ Grid : 32|8@1+ (0.1,0) [0|10.03] "" ECU
 SG_ Moto : 47|12@0+ (1,0) [0|0] "" ECU
BO_ 257 Wide: 8 ECU
 SG_ Big : 0|64@1+ (1,0) [0|0] "" ECU
BO_ 258 Mix: 8 ECU
 SG_ Speed : 4|12@1+ (0.25,0) [0|1023.75] "km/h" ECU
 SG_ Angle : 19|12@0- (0.5,10) [-1014|1033.5] "deg" ECU
 SG_ Gear : 36|3@1+ (1,0) [0|7] "" ECU
VAL_ 256 Pct 255 "SNA" ;
')!
	out := os.join_path(tmp, 'dbc_gen.v')
	tool := sysmodel.tool_binary('dbc2cfg')!
	gen := os.exec([tool, dbc, out])
	assert gen.exit_code == 0, gen.output
	os.write_file(os.join_path(tmp, 'sat_test.v'), "module gen

import math

struct Sent {
	raw u64
	sat bool
}

fn pct(x f64) Sent {
	mut d := [64]u8{}
	sat := frame_pct_set(mut d, x)
	return Sent{frame_pct_raw(d), sat}
}

fn temp(x f64) Sent {
	mut d := [64]u8{}
	sat := frame_temp_set(mut d, x)
	return Sent{frame_temp_raw(d), sat}
}

fn torque(x f64) Sent {
	mut d := [64]u8{}
	sat := frame_torque_set(mut d, x)
	return Sent{frame_torque_raw(d), sat}
}

fn grid(x f64) Sent {
	mut d := [64]u8{}
	sat := frame_grid_set(mut d, x)
	return Sent{frame_grid_raw(d), sat}
}

fn moto(x f64) Sent {
	mut d := [64]u8{}
	sat := frame_moto_set(mut d, x)
	return Sent{frame_moto_raw(d), sat}
}

fn big(x f64) Sent {
	mut d := [64]u8{}
	sat := wide_big_set(mut d, x)
	return Sent{wide_big_raw(d), sat}
}

// Bytes worked out by hand from the DBC's layout, not read back through the accessors under test:
// Speed 100 -> raw 400 = 0x190 from bit 4, Intel: byte 0 high nibble 0, byte 1 0x19;
// Angle -90 -> raw -200 = 0xF38 from bit 19, Motorola: byte 2 low nibble F, byte 3 0x38;
// Gear 5 at bit 36: byte 4 0x50. Byte 0's low nibble, byte 2's high one and the rest are nobody's.
fn test_a_frame_is_the_bytes_its_dbc_says() {
	mut d := [64]u8{}
	d[0] = 0x0A
	d[2] = 0xC0
	assert !mix_speed_set(mut d, 100)
	assert !mix_angle_set(mut d, -90)
	assert !mix_gear_set(mut d, 5)
	assert d[..8] == [u8(0x0A), 0x19, 0xCF, 0x38, 0x50, 0, 0, 0]
	mut rx := [64]u8{}
	for i, b in [u8(0xF5), 0x7F, 0x31, 0x23, 0xAF] {
		rx[i] = b
	}
	assert mix_speed_phys(rx) == 511.75 // 0x7FF
	assert mix_angle_phys(rx) == 155.5 // 0x123 = 291
	assert mix_gear_phys(rx) == 2
}

fn test_unsigned_range() {
	assert pct(42) == Sent{42, false}
	assert pct(100) == Sent{100, false}
	assert pct(150) == Sent{100, true} // fits 8 bits, but not [0|100]
	assert pct(300) == Sent{100, true} // used to wrap to 44
	assert pct(-1) == Sent{0, true} // used to wrap to 255
	assert pct(255) == Sent{255, false} // VAL_ 255 \"SNA\": named, so sent as itself
	assert pct(254) == Sent{100, true}
}

fn test_offset_and_factor_at_the_ends() {
	assert temp(-40) == Sent{0, false}
	assert temp(87.5) == Sent{255, false}
	assert temp(87.74) == Sent{255, false} // rounds onto the end
	assert temp(87.75) == Sent{255, true} // rounds past it
	assert temp(-40.24) == Sent{0, false}
	assert temp(-40.25) == Sent{0, true}
	mut d := [64]u8{}
	d[1] = 0xFF
	assert frame_temp_phys(d) == 87.5
}

fn test_signed_and_scaled() {
	assert torque(-3276.8) == Sent{0x8000, false}
	assert torque(3276.7) == Sent{0x7FFF, false}
	assert torque(-3276.85) == Sent{0x8000, true}
	assert torque(3276.75) == Sent{0x7FFF, true}
	assert torque(-0.1) == Sent{0xFFFF, false}
}

fn test_an_end_off_the_grid() {
	assert grid(10.03) == Sent{100, false}
	assert grid(10.04) == Sent{100, false}
	assert grid(10.05) == Sent{100, true}
}

fn test_no_declared_range_is_the_width() {
	assert moto(4095) == Sent{4095, false}
	assert moto(4096) == Sent{4095, true}
	assert big(1.8446744073709552e19) == Sent{~u64(0), false} // 2^64 - 1 in f64: the top itself
	assert big(1e30) == Sent{~u64(0), true}
	assert big(1e19) == Sent{10000000000000000000, false}
}

fn test_infinities_and_not_a_number() {
	assert pct(math.inf(1)) == Sent{100, true}
	assert torque(math.inf(-1)) == Sent{0x8000, true}
	nan := math.nan()
	assert pct(nan) == Sent{0, true}
	assert torque(nan) == Sent{0, true}
}
")!
	// the test file alone (V compiles the module's other files beside it): `v test` would hand the
	// -path on to a shell unquoted
	r := os.exec([@VEXE, '-enable-globals', '-path', '@vlib|@vmodules|${@VMODROOT}', os.join_path(tmp,
		'sat_test.v')])
	assert r.exit_code == 0, r.output
}

// @verifies REQ-COM-001
// The generated shifts against candb, which walks the DBC's layout bit by bit: signals of every width
// at random places in a 64-byte frame, both byte orders, some running past its end, over random
// payloads. Every raw value of a 32-bit decode loom2v would choose is held to the 64-bit one.
fn test_generated_shifts_are_candbs_bits() {
	tmp := os.join_path(os.vtmp_dir(), 'dbc2cfg_bits_${os.getpid()}')
	os.mkdir_all(tmp)!
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut seed := u32(0x1234567)
	mut next := fn [mut seed] (n int) int {
		seed = seed * 1664525 + 1013904223
		return int((seed >> 8) % u32(n))
	}
	factors := ['1', '0.25', '0.1', '0.01', '-0.5', '3']
	offsets := ['0', '0', '-40', '0.3']
	mut dbc := 'VERSION ""\n'
	mut calls := ''
	mut chosen := 0
	for i in 0 .. 192 {
		width := 1 + i % 64
		order := next(2)
		sign := if next(2) == 0 { '+' } else { '-' }
		// a multiple of 8 now and then, so whole bytes are covered as well as shared ones
		at := if i % 5 == 0 { next(64) * 8 + if order == 0 { 7 } else { 0 } } else { next(512) }
		dbc += 'BO_ ${256 + i} M${i}: 64 ECU\n SG_ S : ${at}|${width}@${order}${sign} (${factors[next(6)]},${offsets[next(4)]}) [0|0] "" ECU\n'
	}
	db := candb.parse_dbc(dbc)!
	assert db.messages.len == 192
	for i, m in db.messages {
		s := m.signals[0]
		calls += '	check(db.messages[${i}].signals[0], m${i}_s_raw, m${i}_s_set_raw, m${i}_s_phys)\n'
		if s.decode_with('f32') == .phys32 {
			chosen++
			calls += '	for r in 0 .. u64(1) << ${s.length} {
		mut d := [64]u8{}
		m${i}_s_set_raw(mut d, r)
		assert m${i}_s_phys32(d) == f32(m${i}_s_phys(d)), "M${i} raw \${r}"
	}
'
		}
	}
	assert chosen > 10, 'only ${chosen} signals decode in 32 bits'
	path := os.join_path(tmp, 'bus.dbc')
	os.write_file(path, dbc)!
	out := os.join_path(tmp, 'dbc_gen.v')
	gen := os.exec([sysmodel.tool_binary('dbc2cfg')!, path, out])
	assert gen.exit_code == 0, gen.output
	os.write_file(os.join_path(tmp, 'bits_test.v'), "module gen

import os
import tools.candb

fn check(s candb.Signal, raw fn (data [64]u8) u64, set_raw fn (mut data [64]u8, raw u64), phys fn (data [64]u8) f64) {
	mut x := u64(88172645463325252)
	for _ in 0 .. 50 {
		mut d := [64]u8{}
		for i in 0 .. 64 {
			x ^= x << 13
			x ^= x >> 7
			x ^= x << 17
			d[i] = u8(x >> 24)
		}
		mut ref := []u8{len: 64, init: d[index]}
		assert raw(d) == s.raw_value(ref), s.str()
		assert phys(d) == s.physical(ref), s.str()
		set_raw(mut d, x) // bits above the width are nobody's
		s.set_raw(mut ref, x)
		for i in 0 .. 64 {
			assert d[i] == ref[i], 'byte \${i} of \${s}'
		}
	}
}

fn test_bits() {
	db := candb.load_dbc_file(os.join_path(os.dir(@FILE), 'bus.dbc'))!
"+calls+"}
")!
	r := os.exec([@VEXE, '-enable-globals', '-path', '@vlib|@vmodules|${@VMODROOT}', os.join_path(tmp,
		'bits_test.v')])
	assert r.exit_code == 0, r.output
}
