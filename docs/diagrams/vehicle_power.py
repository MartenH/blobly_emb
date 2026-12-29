"""Vehicle power in examples/system_full, a draft for discussion (docs/vehicle-power.md)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from drawio import Diagram

out = sys.argv[1]
GREEN, RED, BLUE, GREY, ORANGE = '#2d6a2d', '#b85450', '#6c8ebf', '#666666', '#a05f00'
NOTE = '#333333'
DRAFT = 'A draft for discussion; what is built is listed under "What exists today".'


def lanes(d, xs, titles, top, bottom, w=220):
    for x, title in zip(xs, titles):
        d.box(x - w / 2, top, w, 40, title, 'grey', bold=True, fs=11)
        d.line([(x, top + 40), (x, bottom)], '#999999', arrow=False, dashed=True)


def msg(d, x0, x1, y, label, color='#333333', span=None):
    d.line([(x0, y), (x1, y)], color)
    lo, hi = span or (min(x0, x1), max(x0, x1))
    d.text(lo + 6, y - 16, hi - lo - 12, 14, label, align='center', color=color)


# ---- 1. the power modes ----
m = Diagram('vehicle-power-modes', 'Vehicle power modes', 1100, 700)
m.box(20, 20, 1060, 30, DRAFT + ' h735_node, the gateway, decides the mode.', 'orange', bold=True)
BX, BW, BH = 420, 220, 50
Y = {'Driving': 80, 'Ignition': 190, 'Comfort': 300, 'ParkedAwake': 410, 'ParkedSleep': 520}
PAL = {'Driving': 'green', 'Ignition': 'green', 'Comfort': 'blue', 'ParkedAwake': 'yellow',
       'ParkedSleep': 'grey'}
for name, y in Y.items():
    m.box(BX, y, BW, BH, name, PAL[name], bold=True, fs=13)
UP, DOWN = 480, 580
order = ['ParkedSleep', 'ParkedAwake', 'Comfort', 'Ignition', 'Driving']
ups = ['a wake source with a reason:\ncellular, timer, tester, plug', 'unlock, or a door opened',
       'a start press', 'vehicle moving']
downs = ['no stay-awake reason left,\nand the after-run elapsed', 'locked, or unused for\nthe comfort time',
         'a start press (ignition off)', 'standstill']
for i in range(4):
    lo, hi = Y[order[i]], Y[order[i + 1]]
    m.line([(UP, lo), (UP, hi + BH)], GREEN)
    m.text(180, hi + BH + 17, 290, 26, ups[i], align='right', color=GREEN)
    m.line([(DOWN, hi + BH), (DOWN, lo)], BLUE)
    m.text(590, hi + BH + 17, 220, 26, downs[i], color=BLUE)
# the master's power-on or reset
pa = Y['ParkedAwake'] + BH / 2
m.line([(820, pa), (BX + BW, pa)], ORANGE)
m.text(628, pa - 22, 190, 14, 'power-on, or a reset parked', align='right', color=ORANGE)
# unlock straight from ParkedSleep
ps, cf = Y['ParkedSleep'] + BH / 2, Y['Comfort'] + BH / 2
m.line([(BX, ps), (150, ps), (150, cf), (BX, cf)], GREEN)
m.text(20, 400, 124, 40, 'unlock, or a door\nopened, from\nParkedSleep', color=GREEN)
notes = {'Driving': 'h735_node: can_net and canfd_net; h755_node:\ncan_net; h723_node: canfd_net (table B)',
         'Ignition': 'h735_node: can_net and canfd_net; h755_node:\ncan_net; h723_node: canfd_net (table B)',
         'Comfort': 'h735_node requests can_net and canfd_net;\nh723_node requests canfd_net',
         'ParkedAwake': 'only what the reasons of table C\nneed; DoIP served on eth_net',
         'ParkedSleep': 'nothing requested: every CAN network\nin bus sleep, no cyclic event on eth_net'}
for name, y in Y.items():
    m.text(830, y + 9, 250, 32, notes[name], color=NOTE)
m.text(20, 590, 1060, 104,
       'h735_node\'s PowerMaster FB decides the mode and sends it: PowerMode on can_net (0x110) and canfd_net (0x112), and\n'
       'PowerStatus on eth_net (event 0x8021), the newest wake with it. Other nodes act on the mode and never decide it.\n'
       'The mode is sent in every mode on every awake network, and NM gating stops it at bus sleep; a node that wakes takes\n'
       'the mode from the next frame. After a power-on, or a reset parked, the master starts in ParkedAwake, the after-run its\n'
       'reason; reset in Comfort, Ignition or Driving, it keeps that mode (Q15).\n'
       'A wake during the sleep sequence returns NM to awake (comm/nm) and the master to the mode that source asks for.\n'
       'The after-run (5 s proposed) keeps requesting each network awake when it begins, and no other, before the release.',
       fs=11, color=NOTE, valign='top')
m.write(f'{out}/vehicle-power-modes.drawio.svg')

# ---- 2. the wake fan-out ----
w = Diagram('vehicle-power-wake', 'What a wake source wakes', 1180, 740)
w.box(20, 20, 1140, 30, DRAFT + ' A0..A6 are the rows of table A.', 'orange', bold=True)
BUS = {'can_net': 210, 'canfd_net': 420, 'eth_net': 600}
w.bar(360, BUS['can_net'], 810, 8, 'blue')
w.bar(360, BUS['canfd_net'], 460, 8, 'blue')
w.bar(360, BUS['eth_net'], 810, 8, 'green')
w.text(365, BUS['can_net'] + 10, 400, 16, 'can_net: classic CAN, NM cluster 0x500..0x53F', color='#000000',
       bold=True)
w.text(365, BUS['canfd_net'] + 10, 450, 16, 'canfd_net: CAN-FD, NM cluster 0x500..0x53F', color='#000000', bold=True)
w.text(365, BUS['eth_net'] + 10, 600, 16, 'eth_net: Ethernet, SOME/IP and DoIP, no NM (always on, on the bench)',
       color='#000000', bold=True)
# h735_node: on all three
w.box(140, 170, 150, 470, 'h735_node\nH735G-DK\n\ngateway and\npower master\n\nNM 0x11 on\ncan_net and\non canfd_net\n\n'
      'DoIP entity\n0x07A0', 'blue', bold=True, fs=12)
for bus in ('can_net', 'canfd_net'):
    w.line([(290, BUS[bus] + 4), (360, BUS[bus] + 4)], BLUE, dashed=True, width=2)
    w.text(294, BUS[bus] - 14, 62, 14, 'table B', align='center', color=BLUE, bold=True)
w.line([(290, BUS['eth_net'] + 4), (360, BUS['eth_net'] + 4)], GREY, arrow=False)
# can_net members
w.box(380, 110, 170, 60, 'A5 CAN tester\nblobly_net (no NM:\nhow it wakes is Q5)', 'orange', fs=11)
w.line([(465, 170), (465, BUS['can_net'])], ORANGE, dashed=True)
w.box(600, 110, 160, 60, 'h755_node\nH755, NM 0x12', 'plain', fs=11)
w.line([(680, 170), (680, BUS['can_net'])], GREEN)
w.box(790, 110, 160, 60, 'A6 charge plug\n(no hardware;\nPowerInput plug)', 'orange', fs=11)
w.line([(790, 140), (760, 140)])
w.line([(870, 110), (870, 92), (215, 92), (215, 170)], ORANGE, dashed=True)
# mp257_node: can_net and eth_net
w.box(860, 250, 170, 200, 'mp257_node\nMP257 Linux\nNM 0x14\n\nactive on can_net\nonly while a client\nholds a lease', 'plain',
      fs=11)
w.line([(945, 250), (945, BUS['can_net'] + 8)], GREEN)
w.line([(945, 450), (945, BUS['eth_net'])], GREY, arrow=False)
w.box(1050, 300, 120, 100, 'A2 cellular\n(backend,\nphone app)\nbench:\nblobly_net', 'orange', fs=11)
w.line([(1050, 350), (1030, 350)])
# canfd_net member
w.box(380, 310, 180, 80, 'A1 door, unlock\nbench: PowerInput\nopen, a frame\nfrom the tester', 'orange', fs=11)
w.line([(560, 350), (600, 350)])
w.line([(380, 375), (290, 375)], ORANGE, dashed=True)
w.box(600, 320, 160, 60, 'h723_node\nH723, NM 0x13', 'plain', fs=11)
w.line([(680, 380), (680, BUS['canfd_net'])], GREEN)
# eth_net members
w.box(380, 520, 170, 60, 'A4 DoIP tester\nblobly_net, .190', 'orange', fs=11)
w.line([(465, 580), (465, BUS['eth_net'])], GREY, arrow=False)
# timer
w.box(10, 360, 110, 80, 'A0 power-on\nor reset\nA3 timer:\nbattery check', 'orange', fs=11)
w.line([(120, 400), (140, 400)])
w.text(20, 650, 1140, 86,
       'Green: the node a source acts at requests its own network, which wakes it actively (active wake-up bit set).\n'
       'Blue dashed: h735_node then requests what the mode or the reason needs on the other network (table B, proposed).\n'
       'Orange: the source, and the bench stand-in where there is no hardware. Orange dashed: the tester\'s PowerInput\n'
       'frame stands in, so on the bench h735_node wakes the networks itself. Grey: an attachment to eth_net, which has no NM.',
       fs=11, color=NOTE, valign='top')
w.write(f'{out}/vehicle-power-wake.drawio.svg')

# ---- 3. park and lock, to all silent ----
t = Diagram('vehicle-power-sleep-timeline', 'Park and lock, to every network silent', 1100, 620)
t.box(20, 20, 1060, 30, DRAFT + ' Assumes table B (no request from boot).', 'orange', bold=True)
X0, S = 308, 72.0  # x of t = 0 s, pixels per second


def tx(sec):
    return X0 + sec * S


t.line([(tx(-1.5), 90), (tx(10.4), 90)], '#000000', arrow=False)
for sec in range(-1, 11):
    t.line([(tx(sec), 86), (tx(sec), 94)], '#000000', arrow=False)
    t.text(tx(sec) - 20, 68, 40, 14, f'{sec} s', align='center', color='#000000')
ROWS = ['power mode (h735_node)', 'h735_node NM, can_net', 'h755_node NM', 'mp257_node NM', 'h735_node NM, canfd_net', 'h723_node NM',
        'can_net wire', 'canfd_net wire', 'eth_net']
RY = {name: 110 + i * 40 for i, name in enumerate(ROWS)}
for name, y in RY.items():
    t.text(20, y, 170, 24, name, color='#000000', bold=True)
END = 10.4


def seg(row, a, b, label, pal):
    t.box(tx(a), RY[row], tx(b) - tx(a), 24, label, pal, fs=10)


# the markers first, so the rows drawn over them keep their labels clear
yb = RY['eth_net'] + 34
t.line([(tx(0), 96), (tx(0), yb)], RED, arrow=False, dashed=True)
t.line([(tx(5), 96), (tx(5), yb)], RED, arrow=False, dashed=True)
t.line([(tx(8.15), 96), (tx(8.15), yb)], GREEN, arrow=False, dashed=True)
t.line([(tx(9.35), 96), (tx(9.35), yb)], ORANGE, arrow=False, dashed=True)
seg('power mode (h735_node)', -1.5, 0, 'Comfort', 'blue')
seg('power mode (h735_node)', 0, 5, 'ParkedAwake: after-run (5 s proposed)', 'yellow')
seg('power mode (h735_node)', 5, END, 'ParkedSleep: networks released', 'grey')
for row in ('h735_node NM, can_net', 'h735_node NM, canfd_net'):
    seg(row, -1.5, 5, 'normal_operation: requests (mode, after-run)', 'green')
    seg(row, 5, 8, 'ready_sleep', 'yellow')
seg('h755_node NM', -1.5, 8, 'ready_sleep: released at ignition off, kept up by h735_node\'s NM frames', 'yellow')
seg('h723_node NM', -1.5, 0, 'normal', 'green')
seg('h723_node NM', 0, 8, 'ready_sleep: released at the lock, kept up by h735_node\'s NM frames', 'yellow')
seg('mp257_node NM', -1.5, 8, 'ready_sleep: no lease, sends no NM frame', 'yellow')
for row in ('h735_node NM, can_net', 'h735_node NM, canfd_net', 'h755_node NM', 'h723_node NM', 'mp257_node NM'):
    t.bar(tx(8), RY[row] + 2, tx(8.15) - tx(8), 20, 'orange')
    seg(row, 8.15, END, 'bus_sleep', 'grey')
for row in ('can_net wire', 'canfd_net wire'):
    seg(row, -1.5, 8.15, 'application frames, and NM frames every 1000 ms', 'green')
    seg(row, 8.15, END, 'silent', 'grey')
    for sec in range(-1, 6):
        t.line([(tx(sec), RY[row] - 8), (tx(sec), RY[row] - 1)], GREEN, arrow=False, width=2)
seg('eth_net', -1.5, 5, 'GwStatus, PowerStatus: cyclic events', 'green')
seg('eth_net', 5, END, 'no cyclic event from ParkedSleep on (Q6 a); DoIP served', 'grey')
t.text(tx(0) - 60, yb + 4, 120, 14, 'locked', align='center', color=RED, bold=True)
t.text(tx(5) - 80, yb + 4, 160, 14, 'last demand ends', align='center', color=RED, bold=True)
t.text(tx(8.15) - 70, yb + 20, 140, 14, 'CAN silent, 8.15 s', align='center', color=GREEN, bold=True)
t.text(tx(9.35) - 70, yb + 4, 140, 14, 'bound, 9.35 s', align='center', color=ORANGE, bold=True)
t.text(20, yb + 44, 1060, 104,
       'Timings of can_net and canfd_net in system.toml: msg_cycle_ms 1000, timeout_ms 3000; repeat_ms 200 and wait_sleep_ms 150\n'
       'are system.toml\'s defaults. Green ticks: h735_node\'s NM frames, the last one at the release in the worst case. ready_sleep\n'
       'counts timeout_ms from the last NM frame on the bus, its own included; orange: prepare_bus_sleep, 150 ms.\n'
       'The bound (SYS-REQ-PWR-016, proposed) is repeat_ms + timeout_ms + wait_sleep_ms + 1000 ms after the last demand ends.\n'
       'h755_node released can_net at ignition off, before this starts; h723_node releases canfd_net at the lock. Both follow the power-mode\n'
       'frame and request nothing from boot (Q1). The bench projects\' workshop NM node keeps each network it is on awake.',
       fs=11, color=NOTE, valign='top')
t.write(f'{out}/vehicle-power-sleep-timeline.drawio.svg')

# ---- 4. find my car, through mp257_node ----
f = Diagram('vehicle-power-find-my-car', 'Find my car, through mp257_node', 1010, 940)
f.box(20, 20, 970, 30, DRAFT, 'orange', bold=True)
TCU, DOM, GW, ZA = 130, 380, 630, 880
lanes(f, [TCU, DOM, GW, ZA], ['mp257_node (can_net, eth_net)', 'h755_node (can_net)', 'h735_node (gateway)', 'h723_node (canfd_net)'],
      70, 790)
f.box(TCU - 110, 125, 220, 40, 'a request from the backend\n(cellular): take a lease', 'orange', fs=11)
msg(f, TCU, GW, 185, 'NM 0x514 on can_net (broadcast), active wake-up bit', GREEN, span=(DOM, GW))
f.bar(DOM - 4, 181, 8, 8, 'green')
f.box(DOM - 110, 205, 220, 40, 'passive wake: repeat_message,\nsends 0x512 once', fs=11)
f.box(GW - 110, 205, 220, 56, 'passive wake on can_net;\nmode ParkedAwake, reason\nremote, woken by 0x14', 'blue',
      fs=11)
msg(f, TCU, DOM, 280, 'RemoteRequest 0x121: a new token')
f.box(DOM - 110, 300, 220, 56, 'new token: find my car;\nrequests can_net while it\nacts (Q2)', 'green', fs=11)
msg(f, DOM, GW, 375, 'HeadlightCmdFrame 0x123')
f.box(GW - 110, 395, 220, 56, 'canfd_net is asleep: Q3 decides\nhow it wakes (bridging, demand,\nPN, or Car Wake Up)',
      'orange', fs=11)
msg(f, GW, ZA, 470, 'NM 0x511 on canfd_net, active wake', GREEN)
f.box(ZA - 110, 490, 220, 30, 'passive wake; sends 0x513 once', fs=11)
msg(f, GW, ZA, 540, 'HeadlightCmdFrame_E 0x131')
f.box(ZA - 110, 560, 220, 30, 'LD1 flashes', 'green', fs=11)
msg(f, ZA, GW, 610, 'HeadlightStateFrame 0x135')
msg(f, GW, TCU, 640, 'HeadlightStateFrame_C 0x136', span=(DOM, GW))
f.box(TCU - 110, 660, 220, 40, 'result read off the lamp;\nlease ends: releases can_net', fs=11)
f.box(DOM - 110, 660, 220, 40, 'done acting:\nreleases can_net', fs=11)
f.box(GW - 110, 716, 220, 56, 'no reason left: the after-run\nover can_net and canfd_net, then\nParkedSleep; releases both', 'yellow', fs=11)
f.box(20, 790, 970, 30, 'every node in ready_sleep: can_net and canfd_net reach bus sleep about 3.15 s after their last NM frame',
      'yellow', fs=11)
f.text(20, 835, 970, 100,
       'Today h755_node reads RemoteRequest and does not act on it (nodes/h755_node/ecu.toml), and nothing wakes canfd_net\n'
       'for it. mp257_node\'s NM frames must be 8 bytes: comm/nm_can drops a shorter one.\n'
       'On the bench blobly_net stands in for mp257_node (NM node 0x14 and RemoteRequest) until its daemon exists; its NM frame\n'
       'carries no active wake-up bit. h735_node wakes canfd_net only as Q3 decides; option (b) needs h755_node to say it needs canfd_net.',
       fs=11, color=NOTE, valign='top')
f.write(f'{out}/vehicle-power-find-my-car.drawio.svg')

# ---- 5. approach, unlock and drive ----
a = Diagram('vehicle-power-drive', 'Approach, unlock and drive', 1010, 940)
a.box(20, 20, 970, 30, DRAFT, 'orange', bold=True)
DRV, ZA, GW, DOM = 130, 380, 630, 880
lanes(a, [DRV, ZA, GW, DOM], ['driver (bench stand-in)', 'h723_node (canfd_net)', 'h735_node (gateway)', 'h755_node (can_net)'],
      70, 790)
a.box(DRV - 110, 125, 220, 40, 'approaches, pulls the handle\n(bench: PowerInput open)', 'orange', fs=11)
msg(a, DRV, ZA, 185, 'door handle input')
a.box(ZA - 110, 205, 220, 40, 'local wake: requests canfd_net;\n0x513, active wake-up bit', 'green', fs=11)
msg(a, ZA, GW, 265, 'NM 0x513, AccessRequest 0x137', GREEN)
a.box(GW - 110, 285, 220, 40, 'mode Comfort: requests\ncan_net and canfd_net', 'blue', fs=11)
msg(a, GW, DOM, 345, 'NM 0x511 on can_net, active wake', GREEN)
a.box(DOM - 110, 365, 220, 40, 'passive wake; sends 0x512', fs=11)
msg(a, GW, ZA, 425, 'PowerMode Comfort (canfd_net 0x112)')
msg(a, GW, DOM, 455, 'PowerMode Comfort (can_net 0x110)')
a.box(DRV - 110, 475, 220, 40, 'presses start (bench: PowerInput\npush; h755_node\'s B1 later)', 'orange', fs=11)
msg(a, DRV, DOM, 535, 'start button')
msg(a, DOM, GW, 575, 'StartRequest 0x111')
a.box(GW - 110, 595, 220, 30, 'mode Ignition', 'green', fs=11)
msg(a, GW, DOM, 645, 'PowerMode Ignition')
a.box(DOM - 110, 665, 220, 40, 'powertrain ready:\nrequests can_net itself', 'green', fs=11)
msg(a, DOM, GW, 725, 'VehicleSpeed 0x120 above 0')
a.box(GW - 110, 745, 220, 30, 'mode Driving', 'green', fs=11)
a.box(20, 790, 970, 30, 'In Ignition and Driving: h735_node requests can_net and canfd_net, h755_node can_net, h723_node canfd_net (table B)',
      'green', fs=11)
a.text(20, 835, 970, 100,
       'AccessRequest and StartRequest are proposals. The stand-in for the door, the start press and the car moving is the\n'
       'tester\'s PowerInput frame until the nodes have inputs for them (Q10): on the bench h735_node, not h723_node, wakes both\n'
       'networks, and this sequence is the target design. h723_node\'s PC13 button already forces SteeringAngle.\n'
       'VehicleSpeed is a toy value that is never 0 today (nodes/h755_node/app/powertrain.v), so moving is a request too.',
       fs=11, color=NOTE, valign='top')
a.write(f'{out}/vehicle-power-drive.drawio.svg')

# ---- 6. the power modes and NM ----
n = Diagram('vehicle-power-nm', 'How the power modes and NM fit together', 1120, 820)
LX, LW = 100, 430
layers = [
    (70, 56, 'h735_node\'s PowerMaster (ecu/power): the mode, and its demand per\n'
             'network: a request wakes the network and holds it, a keep only holds', 'blue'),
    (166, 40, 'the power-mode frame: PowerMode 0x110 on can_net, PowerModeE\n'
              '0x112 on canfd_net, every 100 ms. Not an NM frame: it keeps nothing awake', 'yellow'),
    (246, 56, 'each receiver (h755_node, h723_node; ecu/power Received): requests its\n'
              'network while the frame is current and the mode needs its role;\n'
              'past the 300 ms deadline it keeps the last mode and requests nothing', 'green'),
    (342, 56, 'each node\'s requesters, per network: the power demand and keep,\n'
              'a request (boot, the shell\'s nm req), the diagnostic hold.\n'
              'While any is set, its NM frames lack the ready-to-sleep bit', 'plain'),
    (438, 40, 'one NM state machine per network and node (comm/nm), the\n'
              'same in every node: the states on the right', 'plain'),
    (518, 56, 'NM gating: in bus_sleep every application frame stops, the power-mode\n'
              'frame among them; reception deadlines pause, and restart on the wake', 'grey'),
]
for y, h, label, pal in layers:
    n.box(LX, y, LW, h, label, pal, fs=11)
for (y0, h0, _, _), (y1, _, _, _) in zip(layers, layers[1:]):
    n.line([(LX + LW / 2, y0 + h0), (LX + LW / 2, y1)])
# the master's own demand goes to its own requesters
n.line([(LX, 98), (40, 98), (40, 370), (LX, 370)], BLUE)
n.text(46, 210, 50, 40, 'its own\ndemand', color=BLUE)
# the state machine
SW, SH = 170, 44
ST = {'bus_sleep': (560, 80, 'grey'), 'repeat_message': (850, 80, 'green'),
      'normal_operation': (850, 250, 'green'), 'ready_sleep': (850, 420, 'yellow'),
      'prepare_bus_sleep': (560, 420, 'orange')}
for name, (x, y, pal) in ST.items():
    n.box(x, y, SW, SH, name, pal, bold=True)

bx, by = ST['bus_sleep'][:2]
rx, ry = ST['repeat_message'][:2]
nx, ny = ST['normal_operation'][:2]
sx, sy = ST['ready_sleep'][:2]
px, py = ST['prepare_bus_sleep'][:2]
n.line([(bx + SW, by + 16), (rx, ry + 16)], GREEN)
n.text(bx + SW + 4, by - 30, rx - bx - SW - 8, 26, 'a request, demand or hold,\nor an NM frame heard', align='center',
       color=GREEN)
n.line([(rx + 60, ry + SH), (nx + 60, ny)], GREEN)
n.text(rx + 66, ry + SH + 40, 100, 26, 'repeat_ms elapsed,\na requester set', color=GREEN)
n.line([(rx + SW, ry + 22), (rx + SW + 14, ry + 22), (sx + SW + 14, sy + 22), (sx + SW, sy + 22)], BLUE)
n.text(rx + SW + 20, ny + 60, 70, 70, 'repeat_ms\nelapsed,\nnothing\nrequests', color=BLUE)
n.line([(nx + 50, ny + SH), (sx + 50, sy)], BLUE)
n.text(nx - 126, ny + SH + 50, 170, 14, 'nothing requests', align='right', color=BLUE)
n.line([(sx + 106, sy), (nx + 106, ny + SH)], GREEN)
n.text(nx + 112, ny + SH + 90, 62, 26, 'a requester\nset', color=GREEN)
n.line([(sx, sy + 22), (px + SW, py + 22)], ORANGE)
n.text(px + SW + 4, py + 26, sx - px - SW - 8, 26, 'timeout_ms with no NM\nframe on the bus', align='center',
       color=ORANGE)
n.line([(px + 50, py), (bx + 50, by + SH)], GREY)
n.text(bx + 56, 200, 120, 14, 'wait_sleep_ms elapsed', color=GREY)
n.line([(px + 120, py), (rx + 20, ry + SH)], GREEN)
n.text(px + 56, py - 130, 110, 26, 'a requester set, or\nan NM frame heard', color=GREEN)
n.text(rx - 10, ry - 20, SW + 20, 14, 'sends NM frames', align='center', color=NOTE)
n.text(nx + 70, ny - 30, SW - 70, 26, 'sends NM\nframes', color=NOTE)
n.text(sx - 10, sy + SH + 4, SW + 40, 26, 'silent; awake while another\nnode\'s NM frames come', align='center',
       color=NOTE)
n.text(px - 10, py + SH + 4, SW + 20, 26, 'silent; application\nframes still go', align='center', color=NOTE)
n.text(bx - 10, by - 20, SW + 20, 14, 'silent', align='center', color=NOTE)
n.box(560, 520, 520, 54, 'In repeat_message and normal_operation a node sends an NM frame on entry and\n'
      'every msg_cycle_ms. The mode never sets an NM state: it sets a requester,\n'
      'and NM decides when the network sleeps.', 'plain', fs=11)
# Q7, and a normal sleep
n.box(20, 600, 1060, 26, 'The master lost (Q7): its NM frames and its power-mode frames stop together', 'orange',
      bold=True, fs=11)
n.text(20, 632, 1060, 60,
       '1. 300 ms after the last power-mode frame each receiver keeps the last mode for its functions and releases its request.\n'
       '2. Each goes normal_operation -> ready_sleep and sends no more NM frames. 3. With nobody requesting, every node counts\n'
       'timeout_ms from the last NM frame on the bus, spends wait_sleep_ms in prepare_bus_sleep, and reaches bus_sleep, about\n'
       '2.4 to 3.5 s after the master went silent. A receiver that kept requesting by its last mode would hold it for ever.',
       fs=11, color=NOTE, valign='top')
n.text(20, 702, 1060, 110,
       'A normal sleep: the master releases its networks at the end of the after-run. The last mode sent was ParkedSleep, which\n'
       'asks nothing of a receiver, so no receiver is requesting when its network reaches bus_sleep; the deadline pauses there\n'
       'with the frame. While the master still requests a network, a receiver that lost the frame stops requesting and the\n'
       'network stays awake. system_full: msg_cycle_ms 1000, timeout_ms 3000; repeat_ms 200, wait_sleep_ms 150 (the defaults).\n'
       'Unlike AUTOSAR, application frames go on through prepare_bus_sleep and stop at bus_sleep: NM gating has one edge.',
       fs=11, color=NOTE, valign='top')
n.write(f'{out}/vehicle-power-nm.drawio.svg')
