"""Start, sleep and reset on one core and on several (docs/lifecycle.md)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from drawio import Diagram

out = sys.argv[1]
GREEN, RED, BLUE, GREY, ORANGE = '#2d6a2d', '#b85450', '#6c8ebf', '#666666', '#a05f00'

# ---- 1. the ECU modes: ecu.decide ----
d = Diagram('lifecycle-modes', 'The ECU modes', 900, 515)
d.box(40, 80, 130, 44, 'Startup', 'blue', bold=True)
d.box(300, 80, 130, 44, 'Run', 'green', bold=True)
d.box(600, 80, 150, 44, 'PrepareSleep', 'yellow', bold=True)
d.box(600, 240, 150, 44, 'Sleep', 'yellow', bold=True)
d.box(300, 330, 130, 44, 'Shutdown', 'red', bold=True)
d.text(40, 30, 820, 30, 'ecu.decide: one rule, shared by the one-core Lifecycle and the ECU manager across cores.',
       fs=12, color='#000000', bold=True)
# Startup -> Run
d.line([(170, 102), (300, 102)])
d.text(172, 70, 126, 28, 'init_done: every core\nacknowledged Startup', align='center')
# Run -> PrepareSleep, and the abort back
d.line([(430, 94), (600, 94)])
d.text(432, 66, 166, 28, 'nothing asks it awake', align='center')
d.line([(600, 114), (430, 114)], RED)
d.text(432, 118, 166, 28, 'something asks it awake\n(the abort)', align='center', color=RED, bold=True)
# PrepareSleep -> Sleep (the commit)
d.line([(675, 124), (675, 240)])
d.text(683, 160, 170, 28, 'still nothing asks:\nSleep (the commit)', color='#000000')
# Sleep -> Run
d.line([(600, 262), (380, 262), (380, 124)], GREEN)
d.text(390, 266, 205, 28, 'a wake source or any demand\n(a new wake identity)', color=GREEN, bold=True)
# shutdown_req from every mode
d.line([(105, 124), (105, 352), (300, 352)], RED)
d.line([(330, 124), (330, 330)], RED)
d.line([(675, 284), (675, 352), (430, 352)], RED)
d.line([(750, 102), (800, 102), (800, 370), (430, 370)], RED)
d.text(112, 330, 180, 18, 'shutdown_req, from every mode', color=RED, bold=True)
d.text(280, 378, 170, 16, 'terminal: nothing leaves it', color=RED, align='center')
d.text(40, 400, 820, 100,
       '"Asks it awake" is network_busy, diag_active, app_busy or wakeup; shutdown_req is tested first.\n'
       'Under the ECU manager each arrow is a command that every core acknowledges. While one is unacknowledged,\n'
       'only an abort replaces it: Run replaces PrepareSleep, Shutdown replaces anything but Shutdown.\n'
       'After Sleep is commanded a wake waits for every Sleep acknowledgement, then Run is commanded.\n'
       'Today only a ThreadX image that owns a generated satellite runs the manager, with the constant demand\n'
       '{init_done, app_busy}: it goes Startup to Run and stays. No other image has an ECU mode yet.',
       fs=11, color='#333333', valign='top')
d.write(f'{out}/lifecycle-modes.drawio.svg')

# ---- 2. start on one core (a ThreadX node) ----
s = Diagram('lifecycle-start-single', 'Start on one core', 960, 760)
LANES = [(20, 'Boot manager\n([boot] nodes)'), (250, 'Main context\nblob_entry, then boot()'),
         (480, 'comm thread\n(highest priority)'), (710, 'FB threads')]
for i, (x, title) in enumerate(LANES):
    s.box(x, 20, 220, 40, title, 'grey', bold=True, fs=11)
    s.line([(x + 110, 60 if i < 2 else 230), (x + 110, 740)], '#cccccc', arrow=False, dashed=True)
s.box(30, 80, 200, 70, 'reset: park the satellite\n(none on one core), take the\nrequest cell, check the app image',
      fs=11)
s.box(30, 170, 200, 44, 'valid app, no request: jump\n(VTOR, MSP), clocks untouched', 'green', fs=11)
s.box(30, 230, 200, 72, 'otherwise stay: clocks, the\nprogramming session; reset\non 0x11, or back to the app\nafter 10 s of silence', fs=11)
s.line([(130, 150), (130, 170)])
s.line([(230, 192), (260, 192)])
s.box(260, 170, 200, 40, 'crt0: interrupts off,\n.data and .bss, constructors', fs=11)
s.box(260, 225, 200, 54, 'board_clock_init; a clock that\nnever comes up hangs in\nboard_clock_fault (for SWD)', fs=11)
s.box(260, 294, 200, 86, 'boot(): NvM mount and prune;\nwithout NM, erase and compact;\nrestore persisted signals\n("shutdown" ones only if clean)',
      'blue', fs=11)
s.box(260, 395, 200, 40, 'parameters restored\nand published', 'blue', fs=11)
s.box(260, 450, 200, 70, 'ThreadX kernel enter: cycle\ncounter and SysTick start, the\nthreads created, the scheduler\nunmasks interrupts', fs=11)
for y0, y1 in [(210, 225), (279, 294), (380, 395), (435, 450)]:
    s.line([(360, y0), (360, y1)])
s.line([(460, 500), (590, 500), (590, 540)])
s.box(490, 540, 200, 40, 'open the bus, arm Rx;\na dead bus parks it here', fs=11)
s.box(490, 595, 200, 54, 'diagnostics and the 0x27\nstate restored; fault memory\nrestored (ends an open cycle)', 'blue', fs=11)
s.box(490, 664, 200, 40, 'NM init; request the network\n([nm] request, default true)', fs=11)
for y0, y1 in [(580, 595), (649, 664)]:
    s.line([(590, y0), (590, y1)])
s.box(490, 715, 200, 30, 'loop: wait up to 10 ticks, pass', 'green', fs=11)
s.line([(590, 704), (590, 715)])
s.line([(690, 730), (705, 730), (705, 677), (720, 677)])
s.box(720, 638, 200, 66, 'once comm blocks: seed the\nrestored cells, fault init,\nregister the handlers; then\nits up flag (an NM node)', fs=11)
s.box(720, 715, 200, 30, 'dispatch, sleep one tick', 'green', fs=11)
s.line([(820, 704), (820, 715)])
s.text(720, 80, 220, 145,
       'No watchdog runs yet, and an\nexception hangs rather than resets\n(lifecycle step 5).\n\n'
       'On an NM node the ECU manager\nruns with n = 1: boot() creates\nit, the comm thread steps it each\npass, and it commands Run once\nevery FB thread is up.',
       fs=11, color='#333333', valign='top')
s.text(490, 80, 220, 140,
       'The eth thread shares comm\'s\npriority and runs once comm\nblocks. A bare-metal node has\nno boot manager, no boot()\nand no kernel: blob_entry\nopens CAN and calls gen.run().',
       fs=11, color='#333333', valign='top')
s.write(f'{out}/lifecycle-start-single.drawio.svg')

# ---- 3. start on the H755: CM7 owner, CM4 satellite ----
m = Diagram('lifecycle-start-multicore', 'Start on the H755', 1000, 900)
C7, SR, C4 = 210, 500, 790
m.box(C7 - 140, 20, 280, 40, 'CM7: owner, ECU manager', 'blue', bold=True)
m.box(SR - 120, 20, 240, 40, 'SRAM4 (retained, shared)', 'grey', bold=True)
m.box(C4 - 140, 20, 280, 40, 'CM4: satellite', 'blue', bold=True)
for x in (C7, SR, C4):
    m.line([(x, 60), (x, 810)], '#999999', arrow=False, dashed=True)
m.box(60, 72, 880, 30, 'reset: both cores start at once (factory option bytes): the CM7 from bank 1, the CM4 from bank 2',
      'yellow', fs=11)
m.box(C4 - 130, 118, 260, 44, 'crt0, then boot(): xcore_wait_clocks\nspins on CLKR, no timeout', fs=11)
m.bar(C4 - 4, 162, 8, 300)
m.text(C4 + 12, 300, 170, 28, 'parked: no clock or\nSysTick before release', color=ORANGE, bold=True)
m.box(C7 - 140, 118, 280, 44, '[boot] boot manager: park the satellite\n(retract CLKR), check the image, jump', fs=11)
m.box(C7 - 140, 176, 280, 30, 'board_clock_init: 400 MHz, HCLK 200 MHz', fs=11)
m.box(C7 - 140, 220, 280, 44, 'boot(): owner_begin closes the gate, a new\nodd nonce; down channels; commit opens it', fs=11)
m.line([(C7 + 140, 242), (SR - 4, 242)], BLUE)
m.text(SR + 8, 234, 200, 16, 'owner nonce, gate opened', color=BLUE)
m.box(C7 - 140, 278, 280, 44, 'NvM and parameters restored; what a\nCM4 FB needs is published down', 'blue', fs=11)
m.line([(C7 + 140, 300), (SR - 4, 300)], BLUE)
m.text(SR + 8, 292, 200, 16, 'down channels', color=BLUE)
m.box(C7 - 140, 336, 280, 44, 'ECU manager: new_coordinator(n = 2)\nholds Startup (seq 1); published', 'green', fs=11)
m.line([(C7 + 140, 358), (SR - 4, 358)], BLUE)
m.text(SR + 8, 350, 200, 16, 'command cell (Startup)', color=BLUE)
m.box(C7 - 140, 394, 280, 44, 'xcore_clocks_ready: the release carries\nthe nonce, written before CLKR', fs=11)
m.line([(C7 + 140, 416), (SR - 4, 416)], BLUE)
m.text(SR + 8, 408, 200, 16, 'release identity, then CLKR', color=BLUE)
m.line([(SR + 4, 450), (C4 - 4, 462)], GREEN)
m.text(SR + 20, 434, 260, 16, 'the CM4 takes CLKR and consumes it', color=GREEN, bold=True)
m.box(C7 - 140, 452, 280, 30, 'kernel enter (no wait for the CM4)', fs=11)
m.box(C4 - 130, 476, 260, 72, 'binds boot = the release identity\nonly while the owner gate is open\nfor it (xcore_sat_boot), else 0;\nack cell init; kernel enter', fs=11)
m.box(C7 - 140, 496, 280, 44, 'comm thread: g_life.start(now): Startup is\ntimed from here, not from boot()', fs=11)
m.box(C7 - 140, 556, 280, 30, 'each FB thread: init, then its up flag', fs=11)
m.box(C4 - 130, 562, 260, 30, 'each FB thread: init, then its up flag', fs=11)
m.box(C4 - 130, 606, 260, 44, 'first thread, life_serve: once every\nCM4 thread is up, take Startup, ack', 'green', fs=11)
m.line([(C4 - 130, 628), (SR + 4, 628)], GREEN)
m.text(SR + 8, 640, 160, 16, 'ack cell (core 1)', color=GREEN)
m.line([(SR - 4, 660), (C7 + 140, 660)], GREEN)
m.box(C7 - 140, 642, 280, 58, 'life_step each pass: core 0 acks once its\nthreads are up; reads the CM4\'s ack;\nsteps with {init_done, app_busy}', 'green', fs=11)
m.box(C7 - 140, 716, 280, 44, 'every core acked in transition_ms:\nRun (seq 2) published', 'green', fs=11)
m.line([(C7 + 140, 738), (SR - 4, 738)], BLUE)
m.line([(SR + 4, 738), (C4 - 130, 760)], BLUE)
m.box(C4 - 130, 748, 260, 30, 'takes Run, acks', fs=11)
m.box(C7 - 140, 776, 280, 30, 'mode Run; the demand keeps it there', 'green', fs=11)
m.text(60, 820, 880, 70,
       'A core that misses transition_ms is latched in g_life.failed and nothing more is commanded; no reset follows yet (step 5).\n'
       'A satellite built from another layout fails the gate and binds 0, so its startup fails naming it.\n'
       'The CM7 never waits for the CM4: the coordinator\'s transition time is the one bound on its start.',
       fs=11, color='#333333', valign='top')
m.write(f'{out}/lifecycle-start-multicore.drawio.svg')

# ---- 4. sleep and wake today: NM drives it ----
t = Diagram('lifecycle-sleep-today', 'Sleep and wake today', 1020, 560)
BAND = [(20, 150, 'normal_operation\nsends NM', 'green'), (170, 150, 'ready_sleep\nsilent on NM', 'yellow'),
        (320, 170, 'prepare_bus_sleep\nwait_sleep', 'yellow'), (490, 330, 'bus_sleep', 'grey'),
        (820, 180, 'repeat_message\nsends NM at once', 'green')]
t.text(20, 20, 400, 18, 'NM state (comm/nm), per bus', fs=11, color='#000000', bold=True)
for x, w, label, pal in BAND:
    t.box(x, 70, w, 44, label, pal, fs=11)
for x, label in [(170, 'released, and\nno diagnostic hold'), (320, 'timeout with\nno NM traffic'),
                 (490, 'wait_sleep\nelapsed'), (820, 'peer NM frame, nm req\nor a diagnostic hold')]:
    t.text(x - 75, 38, 150, 28, label, align='center', color='#333333')
t.text(20, 130, 300, 16, 'NvM (comm thread, end of the pass)', color='#000000', bold=True)
t.line([(330, 125), (330, 175)], BLUE, arrow=False, width=2)
t.box(250, 175, 160, 58, 'flush every value,\nthe clean marker,\nthen erase_pending', 'blue', fs=11)
t.line([(500, 125), (500, 175)], BLUE, arrow=False, width=2)
t.box(420, 175, 170, 58, 'the same again; no\nmarker while the fault\ncycle is ending', 'blue', fs=11)
t.box(605, 175, 200, 58, 'a write in bus sleep: a\none-pass flush and the\nmarker, never an erase', 'blue', fs=11)
t.box(830, 175, 170, 44, 'nothing is flushed\non a wake', fs=11)
t.text(20, 250, 300, 16, 'what the node transmits (nm_up)', color='#000000', bold=True)
t.bar(20, 272, 470, 14, 'green')
t.bar(490, 272, 330, 14, 'red')
t.bar(820, 272, 180, 14, 'green')
t.text(30, 290, 450, 28, 'COM, telemetry, diagnostic answers, trace, shell, the CM4\'s\nsignals: all still sent through prepare_bus_sleep', color='#333333')
t.text(500, 290, 310, 28, 'silent on the NM bus; replies wait; routes\nto other buses and Ethernet go on', color=RED)
t.text(830, 290, 170, 28, 'resume with\ncurrent values', color=GREEN)
t.text(20, 335, 300, 16, 'fault operation cycle (follows NM by default)', color='#000000', bold=True)
t.box(490, 355, 315, 44, 'end asked at bus_sleep, ended after a grace\n(at least 100 ms); its write lays the marker', 'orange', fs=11)
t.box(830, 355, 170, 44, 'a new cycle\nstarts on the wake', 'orange', fs=11)
t.text(20, 420, 980, 130,
       'Nothing powers down: the comm thread passes at least every 10 ticks, FB threads keep dispatching on both cores, Ethernet\n'
       'and DoIP keep serving, no WFI or Stop mode is entered and the CAN transceiver stays in normal mode (lifecycle step 4).\n'
       'The ECU manager is not involved: its demand keeps Run, so the CM4 gets no command and runs on.\n'
       'CAN diagnostic requests are dropped in bus sleep (a tester wakes the bus first); DoIP requests are served, and one that\n'
       'opens a session or owes an answer holds the network, which wakes it. On the H755 an erase stalls the CM4\'s bank-2 fetches.',
       fs=11, color='#333333', valign='top')
t.write(f'{out}/lifecycle-sleep-today.drawio.svg')

# ---- 5. sleep and wake planned in lifecycle step 3 ----
p = Diagram('lifecycle-sleep-step3', 'Sleep and wake in lifecycle step 3 (planned)', 1000, 655)
NM, MG, SAT = 140, 470, 820
p.box(20, 20, 960, 30, 'PLANNED: lifecycle step 3, decided 2026-12-02. Nothing here is built yet.', 'orange', bold=True,
      fs=12)
p.box(NM - 120, 66, 240, 40, 'NM (CM7 comm thread)', 'grey', bold=True)
p.box(MG - 150, 66, 300, 40, 'ECU manager, core 0 (CM7 comm thread)', 'blue', bold=True)
p.box(SAT - 130, 66, 260, 40, 'CM4 (satellite)', 'blue', bold=True)
for x in (NM, MG, SAT):
    p.line([(x, 106), (x, 505)], '#999999', arrow=False, dashed=True)
p.box(NM - 100, 122, 200, 44, 'enters bus_sleep:\nawake() is false', fs=11)
p.line([(NM + 100, 144), (MG - 150, 144)])
p.text(NM + 102, 112, 76, 28, 'network_busy\n= false', color='#333333', align='center')
p.box(MG - 150, 122, 300, 44, 'diag_active false too: PrepareSleep\nis issued and published', 'yellow', fs=11)
p.line([(MG + 150, 144), (SAT - 130, 150)], BLUE)
p.box(SAT - 120, 136, 240, 44, 'takes it, acknowledges at once\n(no work asked in step 3)', fs=11)
p.line([(SAT - 120, 176), (MG + 150, 196)], GREEN)
p.box(MG - 150, 186, 300, 86, 'every other core has acknowledged: core 0\nwrites its own and the CM4\'s persistent data\nand the fault memory; the marker only if the\nword is 0 and no fault-cycle end is pending', 'blue', fs=11)
p.box(MG - 150, 286, 300, 44, 'core 0 acknowledges; then erase_pending\nand one erase-free retry if refused', 'blue', fs=11)
p.text(MG + 160, 286, 200, 44, 'nothing is timed here: no\ncommand is pending', color=ORANGE, bold=True)
p.box(MG - 150, 344, 300, 44, 'next pass: Sleep issued (Run instead if\nNM woke meanwhile)', 'yellow', fs=11)
p.line([(MG + 150, 366), (SAT - 120, 372)], BLUE)
p.box(SAT - 120, 358, 240, 30, 'takes Sleep, acknowledges', fs=11)
p.line([(SAT - 120, 384), (MG + 150, 404)], GREEN)
p.box(MG - 150, 400, 300, 30, 'every core acknowledged: mode Sleep', 'yellow', fs=11)
p.box(NM - 100, 452, 200, 44, 'a peer NM frame:\nawake() is true', fs=11)
p.line([(NM + 100, 474), (MG - 150, 474)], GREEN)
p.box(MG - 150, 452, 300, 44, 'Run issued under a new wake identity', 'green', fs=11)
p.line([(MG + 150, 474), (SAT - 120, 480)], BLUE)
p.box(SAT - 120, 466, 240, 30, 'takes Run, acknowledges', fs=11)
p.text(20, 520, 960, 190,
       'One core (sysnode, n = 1): the same, without the CM4. Every ThreadX image with NM enabled or a generated satellite runs it.\n'
       'A CM4 that misses transition_ms: g_life.failed names it; core 0 still writes, the word carries its bit and no marker is laid.\n'
       'Until step 5, a failed lifecycle falls back to today\'s flush on NM\'s edges.\n'
       'Coordinator.unwritten names the cores whose data was not written, readable over SWD in g_life.\n'
       'FBs keep dispatching and outputs are left alone in step 3; a write made in bus sleep still re-lays the marker.\n'
       'On domain the fault cycle is still ending at the write, so the marker comes from the in-sleep flush after it ends.\n'
       'sysnode\'s eth thread holds its SOME/IP events while the core prepares to sleep or sleeps.\n'
       'Step 4 then adds low power (the CM4 in a state-keeping mode, the CM7 last); step 5 resets on a failed transition.',
       fs=11, color='#333333', valign='top')
p.write(f'{out}/lifecycle-sleep-step3.drawio.svg')

# ---- 6. ECUReset and power loss ----
r = Diagram('lifecycle-reset', 'ECUReset and power loss', 1000, 620)
TS, CT = 90, 380
r.box(20, 20, 600, 30, 'ECUReset (0x11 01 or 03) and the programming handoff (0x10 02)', 'grey', bold=True, fs=12)
r.box(TS - 70, 66, 140, 36, 'tester', 'blue', bold=True)
r.box(CT - 150, 66, 300, 36, 'node: comm thread', 'blue', bold=True)
for x in (TS, CT):
    r.line([(x, 102), (x, 540)], '#999999', arrow=False, dashed=True)
r.line([(TS, 122), (CT - 150, 122)])
r.text(TS + 10, 104, 200, 16, '11 01, 11 03 or 10 02', color='#000000')
r.box(CT - 150, 112, 300, 44, 'answer queued; one that cannot be\nqueued cancels the reset', fs=11)
r.line([(CT - 150, 166), (TS, 172)], GREEN)
r.text(TS + 10, 174, 140, 16, '51 xx (or 50 02)', color=GREEN)
r.box(CT - 150, 186, 300, 44, 'drain: CAN Tx FIFO up to 20 ms;\nDoIP TCP up to 500 ms', fs=11)
r.box(CT - 150, 244, 300, 44, 'fault reports consumed, snapshots taken;\nan ending cycle ended (NM node)', 'orange', fs=11)
r.box(CT - 150, 302, 300, 58, 'NvM flush with erase, the marker if\neverything is durable; a failure holds\nthe reset, at most 20 passes', 'blue', fs=11)
r.box(CT - 150, 374, 300, 30, '10 02 only: the boot request cell (SRAM4)', fs=11)
r.box(CT - 150, 418, 300, 44, 'SYSRESETREQ: every thread, and the\nCM4, runs until this instant', 'red', fs=11)
r.box(CT - 150, 476, 300, 58, 'boot manager: park the satellite, take\nthe request: the programming session,\nor jump to a valid app', fs=11)
for y0, y1 in [(230, 244), (288, 302), (360, 374), (404, 418), (462, 476)]:
    r.line([(CT, y0), (CT, y1)])
r.text(20, 550, 600, 80,
       'Both sub-functions do the same on a target. The CM4 is never told: no lifecycle command goes out.\n'
       'Without [boot] the reset simply restarts the application. The h755_threadx example\'s shell "boot"\n'
       'command resets at once, with no answer, drain or flush.',
       fs=11, color='#333333', valign='top')
r.box(660, 20, 320, 30, 'Power loss', 'grey', bold=True, fs=12)
steps = [('no handler runs: there is no\nbrown-out or PVD code', 'red'),
         ('an append cut short leaves a torn\nrecord: its CRC fails, the previous\nvalue wins', 'plain'),
         ('mount: clean only when the newest\nvalid record is the clean marker', 'blue'),
         ('"now" values: from their newest\nrecord (at most the write floor plus\none comm pass lost)', 'blue'),
         ('"shutdown" values: only when clean,\notherwise their defaults', 'blue'),
         ('fault memory: a cycle the image\nleft open is ended at restore', 'orange')]
y = 66
for i, (txt, pal) in enumerate(steps):
    h = 16 * (txt.count('\n') + 1) + 12
    r.box(670, y, 300, h, txt, pal, fs=11)
    if i:
        r.line([(820, y - 14), (820, y)])
    y += h + 14
r.text(660, y + 4, 330, 80,
       'Clean after a cut in NM bus sleep: the sleep edges\nand every write there lay the marker, once a fault\ncycle\'s end is written. Unclean after a cut while\nrunning once anything was journalled since the\nlast marker.',
       fs=11, color='#333333', valign='top')
r.write(f'{out}/lifecycle-reset.drawio.svg')
