module main

// The chimes a screen plays (boards/h735dk/chime.c, docs/display.md "Sound") on the host: that a note is the
// pitch asked for, dies away as asked and neither clicks nor runs over 16 bits. The board plays the samples as
// they are here.

import math

#flag -I @VMODROOT/boards/h735dk
#flag @VMODROOT/boards/h735dk/chime.c
#include "chime.h"

@[typedef]
struct C.chime_note_t {
mut:
	hz      u16
	at_ms   u16
	half_ms u16
	peak    u16
}

fn C.chime_render(&i16, u32, &C.chime_note_t, u32)

const rate = 16000
const per_ms = rate / 1000

fn note(hz u16, at_ms u16, half_ms u16, peak u16) C.chime_note_t {
	return C.chime_note_t{
		hz:      hz
		at_ms:   at_ms
		half_ms: half_ms
		peak:    peak
	}
}

fn render(ms int, notes []C.chime_note_t) []i16 {
	mut out := []i16{len: ms * per_ms, init: i16(0x5555)}
	C.chime_render(out.data, u32(out.len), notes.data, u32(notes.len))
	return out
}

// rises: how often the samples of a stretch go from below zero to zero or above, once a period
fn rises(s []i16, from_ms int, to_ms int) int {
	mut n := 0
	for i in from_ms * per_ms + 1 .. to_ms * per_ms {
		if s[i - 1] < 0 && s[i] >= 0 {
			n++
		}
	}
	return n
}

fn strongest(s []i16, from_ms int, to_ms int) int {
	mut m := 0
	for i in from_ms * per_ms .. to_ms * per_ms {
		v := if s[i] < 0 { -int(s[i]) } else { int(s[i]) }
		m = if v > m { v } else { m }
	}
	return m
}

// loudness: the root mean square of a stretch
fn loudness(s []i16, from_ms int, to_ms int) f64 {
	mut sum := 0.0
	for i in from_ms * per_ms .. to_ms * per_ms {
		sum += f64(s[i]) * f64(s[i])
	}
	return math.sqrt(sum / f64((to_ms - from_ms) * per_ms))
}

fn test_a_note_has_its_pitch_and_dies_away_at_its_pace() {
	for hz in [u16(262), 523, 1047, 2000] {
		s := render(1200, [note(hz, 0, 200, 10000)])
		n := rises(s, 100, 1100)
		assert n >= int(hz) - 1 && n <= int(hz) + 1, '${hz} Hz: ${n} periods in a second'
		left := loudness(s, 300, 400) / loudness(s, 100, 200)
		assert left > 0.49 && left < 0.51, '${hz} Hz: ${left} of it left after 200 ms'
	}
}

fn test_a_note_starts_when_it_is_struck() {
	s := render(400, [note(1000, 150, 100, 10000)])
	assert strongest(s, 0, 150) == 0
	assert strongest(s, 150, 170) > 8000
}

fn test_a_chime_starts_at_zero_and_ends_in_silence_however_long_it_rings() {
	s := render(500, [note(600, 0, 60000, 20000)])
	assert s[0] == 0
	assert strongest(s, 0, 1) < 5000 // a 4 ms start: no click
	assert strongest(s, 465, 475) > 15000
	assert strongest(s, 485, 495) < 10000 // the fade is half way
	assert strongest(s, 495, 500) == 0
}

fn test_a_strong_note_and_notes_together_stay_in_16_bits() {
	for hz in [u16(262), 1047, 2000] {
		assert strongest(render(200, [note(hz, 0, 60000, 32767)]), 0, 200) <= 32767
	}
	// too strong together: held at the limit, not wrapped round to the other sign
	s := render(200, [note(500, 0, 60000, 32767), note(500, 0, 60000, 32767)])
	assert strongest(s, 0, 170) == 32767
	n := rises(s, 10, 170)
	assert n >= 79 && n <= 81, '${n}'
}

fn test_a_note_struck_after_the_end_is_not_played() {
	assert strongest(render(100, [note(1000, 500, 100, 10000)]), 0, 100) == 0
}
