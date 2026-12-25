module main

// e2e: build the example, run the binary in a scratch cwd, and drive it through
// the sim's file mirror — input files in, output files out (docs/io.md sim story).
//
// Button -> LED: a pressed input reaches the app as a signal (REQ-IO-001), the
// app's output signal reaches the pin (REQ-IO-002), and the output holds its
// configured init (1 — deliberately distinct from the app's unpressed command 0)
// from startup, BEFORE the first app command (REQ-IO-009). The startup-fault leg
// is observed too: io/UserButton is absent at boot, so the counted fault must
// surface on stderr.
//
// Analog input -> threshold LED: the value shape of the ADC path, a full u16
// count (REQ-IO-019). Analog input -> PWM duty: the duty's value semantics,
// permille + clamp (REQ-IO-023). The continuous scan, the circular DMA and the
// timer itself are hardware, checked on the H755 by
// examples/h755_io_analog/bench_test.sh and not asserted here.
// @verifies REQ-IO-001 REQ-IO-002 REQ-IO-009 REQ-IO-012 REQ-IO-013
// @verifies REQ-IO-019 REQ-IO-023

import os
import time

const example_dir = os.real_path(os.dir(@FILE))

fn testsuite_begin() {
	// V=@VEXE: the nested make must use the V running THIS test, not rely on PATH
	build := os.exec(['make', '-C', example_dir, 'V=${@VEXE}'])
	assert build.exit_code == 0, build.output
}

// scratch is a working directory for one run, with an empty io/ in it, so the
// mirror files never land in the example dir.
fn scratch(name string) !string {
	work := os.join_path(os.temp_dir(), 'io_e2e_${name}_${os.getpid()}')
	os.rmdir_all(work) or {}
	os.mkdir_all(os.join_path(work, 'io'))!
	return work
}

// poke writes an input the way tools/ioset does: write-then-rename, atomic.
fn poke(work string, name string, value string) ! {
	tmp := os.join_path(work, 'io', '.${name}.tmp')
	os.write_file(tmp, '${value}\n')!
	os.rename(tmp, os.join_path(work, 'io', name))!
}

fn pin(work string, name string) string {
	return (os.read_file(os.join_path(work, 'io', name)) or { '' }).trim_space()
}

// pin_reads polls an output until it satisfies `ok`, at most 500 polls 1 ms apart.
fn pin_reads(work string, name string, ok fn (string) bool) bool {
	for _ in 0 .. 500 {
		if ok(pin(work, name)) {
			return true
		}
		time.sleep(1 * time.millisecond)
	}
	return false
}

fn test_button_drives_led() {
	work := scratch('button')!
	// the analog input has a sample, so the one input missing at boot is the button
	poke(work, 'PotVolt', '0')!
	mut p := os.new_process(os.join_path(example_dir, 'bin', 'app'))
	p.set_work_folder(work)
	p.set_redirect_stdio() // capture stderr: the startup-fault diagnostic leg
	p.run()
	defer {
		p.signal_kill()
		p.wait()
		os.rmdir_all(work) or {}
	}

	// startup: run() prints the fault line AFTER io init + boot publish and
	// BEFORE spawning any thread — a deterministic barrier. At that instant
	// LedGreen must already hold the driver-established init (1); no thread
	// has run yet, so a loaded host cannot race the app's first command past
	// this assert.
	mut barrier := ''
	for _ in 0 .. 5000 {
		barrier = p.stderr_read()
		if barrier.contains('startup fault') {
			break
		}
		time.sleep(1 * time.millisecond)
	}
	assert barrier.contains('startup fault'), 'no pre-spawn stderr barrier observed'
	first := pin(work, 'LedGreen')
	assert first == '1', 'at the pre-spawn barrier LedGreen was "${first}" — init (1) not established'

	// then the app's first command lands: 0, button unpressed. With no
	// io/UserButton file the checked reads publish NOTHING, so this 0 is the
	// FB running on its port default (false), never a fabricated sample.
	cleared := pin_reads(work, 'LedGreen', |v| v == '0')
	assert cleared, 'LedGreen never left init for the unpressed app command'
	// the fault-leg proof: the input file still must not exist here — nothing
	// seeded it, so the 0 above cannot have come from a published sample
	assert !os.exists(os.join_path(work, 'io', 'UserButton')), 'io/UserButton exists before the test wrote it — an input was seeded'
	// ...and the fault must be OBSERVED, not just counted: io/UserButton was
	// absent at boot, so run() must have reported it on stderr (REQ-IO-009)
	// (the stderr barrier above already proved the observable fault report)

	// press the button
	poke(work, 'UserButton', '1')!

	// input -> signal -> FB -> signal -> output, within the io/app cadences.
	// The bound stays well under a second so a 1 Hz cadence regression MUST still
	// fail (REQ-IO-012/013), but it is 500 ms rather than 100 ms: on a loaded
	// 2-core CI runner two parallel test jobs plus this app share the machine, and
	// the 100 ms budget starved often enough to flake (seen on emb#210's run — a
	// docs-only diff). Scheduling slack is not a cadence regression.
	// WHAT THIS BOUND VERIFIES — and what it deliberately does not (codex #214): a
	// shared CI runner can stall any stage arbitrarily, so a host wall-clock bound can
	// only catch ORDER-OF-MAGNITUDE regressions (a ~1 Hz pipeline must fail; a 100 ms
	// stage may pass). The EXACT configured 10 ms cadence of REQ-IO-012/013 is carried
	// by the h755-io-hardware bench sign-off (requirements/verifications.toml), where
	// the stages own the CPU. Loop shape: READ FIRST, then check the deadline — the
	// observation's own timestamp decides, so a flip seen after the deadline never
	// passes and a flip during the final sleep is still read on the next iteration
	// (boundary error bounded by one poll, the polling limit).
	mut lit := false
	mut observed_ms := f64(0)
	sw := time.new_stopwatch()
	for {
		if pin(work, 'LedGreen') == '1' {
			observed_ms = f64(sw.elapsed().microseconds()) / 1000.0
			lit = true
			break
		}
		if sw.elapsed() >= 500 * time.millisecond {
			break
		}
		time.sleep(1 * time.millisecond)
	}
	assert lit, 'LedGreen did not follow UserButton within 500ms of io/app cadences'
	assert observed_ms <= 500.0, 'LedGreen observed only after the 500ms deadline (${observed_ms:.1f}ms)'
}

// The ADC path: a count on the analog input drives the Dimmer FB across mid-scale, flipping LedHi.
// Proves config -> codegen -> io.adc_read -> FB -> io.gpio_write in the generated stack.
fn test_analog_input_drives_threshold_led() {
	work := scratch('adc')!
	// a real analog sample BEFORE launch, so the boot publish reads it
	poke(work, 'PotVolt', '1000')!
	mut p := os.new_process(os.join_path(example_dir, 'bin', 'app'))
	p.set_work_folder(work)
	p.run()
	defer {
		p.signal_kill()
		p.wait()
		os.rmdir_all(work) or {}
	}

	// low (1000 < 2048) -> LedHi 0
	assert pin_reads(work, 'LedHi', |v| v == '0'), 'LedHi never settled to 0 for a low analog input'
	// above mid-scale -> LedHi 1
	poke(work, 'PotVolt', '3500')!
	assert pin_reads(work, 'LedHi', |v| v == '1'), 'LedHi never lit when the analog input crossed mid-scale'
	// back down -> LedHi 0 (a full-range u16 value, not a 0/1 gpio coercion)
	poke(work, 'PotVolt', '200')!
	assert pin_reads(work, 'LedHi', |v| v == '0'), 'LedHi never cleared when the analog input dropped'
}

// The PWM path: the same input ramps the FanDuty output; the mirror holds the duty permille, not a
// 0/1 gpio value. Proves config -> codegen -> io.pwm_write in the generated stack.
fn test_analog_input_ramps_pwm_duty() {
	work := scratch('pwm')!
	poke(work, 'PotVolt', '0')!
	mut p := os.new_process(os.join_path(example_dir, 'bin', 'app'))
	p.set_work_folder(work)
	p.run()
	defer {
		p.signal_kill()
		p.wait()
		os.rmdir_all(work) or {}
	}

	// full scale -> duty near 1000 (a full permille, not a gpio 0/1)
	poke(work, 'PotVolt', '4095')!
	assert pin_reads(work, 'FanDuty', |v| v.int() >= 990), 'FanDuty never reached full scale for a full-scale input'
	// mid scale -> ~500 permille (a proportional duty, not a level)
	poke(work, 'PotVolt', '2048')!
	assert pin_reads(work, 'FanDuty', |v| v.int() > 450 && v.int() < 550), 'FanDuty never tracked mid-scale as a proportional duty'
}
