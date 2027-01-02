# Vehicle power: what wakes the car and what puts it to sleep

This page is about the whole car, `examples/system_full`, not one ECU. It answers three questions.
What wakes the car? What keeps each network awake? When does the car go back to sleep? One ECU's
part (its modes, its flushes, its network management) is in [lifecycle.md](lifecycle.md) and
[nm.md](nm.md).

> **Status: a draft for discussion.** Nothing on this page beyond what it cites as code exists. The
> power master decides the mode from the bench stand-in's requests (PowerInput, a frame the tester sends) and
> sends it as PowerMode on can_net and PowerModeE on canfd_net, and as part of PowerStatus on eth_net, and
> requests its networks by the mode and the after-run (tables B and C);
> h755_node and h723_node request their networks by the mode frame they receive. The inputs' own frames
> (AccessRequest, StartRequest), the other frames, the reasons of table C but charging, remote and diagnostics, the receivers' other rules and the sleep test are all proposals. Every id
> written as *proposed* is not in `system.toml` or a DBC. The requirements are
> `SYS-REQ-PWR-*` in [`requirements/system.toml`](../requirements/system.toml), all draft.
> SYS-REQ-PWR-002 and 003 are verified by `ecu/power`'s unit tests; 004, 020, 026 and 027 are covered
> by `power_modes.lua`, which passes on the bench (027's halt test given commands that halt and
> reset h735_node), and the others by nothing yet.

What exists today:

- NM per bus: one cluster on can_net and one on canfd_net. h735_node requests can_net and canfd_net by the mode
  and the after-run (below), from power-on; h755_node requests can_net and h723_node
  canfd_net by the mode frame they receive, as tables B and C say, and nothing before they receive one
  ([nm.md](nm.md), `demand`). So the car sleeps after the master's after-run unless something
  wakes it.
- `nm req` / `nm rel` on the shells of h735_node and h755_node. h723_node has no shell.
- Two holds, which wake and keep a network up as a request does (`comm/nm/nm.v:79-95`): the
  diagnostic hold, while an exchange is in flight or a non-default session lasts
  (`tools/loom2v/gen_diag.v:1231-1235`), and the routed-DoIP hold on canfd_net, while a DoIP exchange
  routed to h723_node is in flight (`tools/loom2v/gen_nm.v:364`).
- NM-gated transmission: a node in `bus_sleep` sends nothing on its NM bus but its NM frames
  (`tools/loom2v/gen.v:3399-3441`; [nm.md](nm.md), "NM-gated transmission"; REQ-COM-007, draft).
- The power master: `ecu/power` decides the mode (the transitions, the after-run, the comfort time),
  and h735_node's PowerMaster FB sends it as PowerMode 0x110 on can_net and PowerModeE 0x112 on canfd_net,
  each with the start value ParkedAwake.
  Its inputs are the bench stand-in's requests, PowerInput 0x113 on can_net, which a test sends
  ("The power master's inputs on the bench"), and the can_net nodes whose NM frames request the
  network, from which it takes the remote reason, and its own diagnostic server, from which it takes
  the diagnostics reason (table C). With none it reads ParkedAwake for the
  after-run after power-on, then ParkedSleep. Reset in Comfort, Ignition or Driving it keeps the
  mode (`PowerKept`, Q15).
  h735_node's power demand (`nm_demand = "NmDemand"`, [nm.md](nm.md)) is what `ecu/power` asks of
  each network ("The master's requests", below); the shell's `nm req` on h735_node still keeps both up
  in ParkedSleep, as an operator's override.
  The master keeps a record of its networks' last four wakes, readable at DID 0x0110 ("The wake
  record"), and names the nodes still requesting a network it released longer than the sleep bound
  ago, at DIDs 0x0111 (can_net) and 0x0112 (canfd_net) (SYS-REQ-PWR-020, S11). It tells h735_node's diagnostic server whether the mode is a parked one (`[uds] ready`,
  [diagnostics.md](diagnostics.md)): outside them the programming handoff is refused and DoIP's
  diagnostic power mode answers "not ready" (SYS-REQ-PWR-026, Q11). h755_node and h723_node refuse the
  handoff too, by the last mode they received.
  h735_node's screen shows the mode and each network's NM state, the nodes requesting it and any
  frame heard while it is asleep, and its Start and Stop buttons drive the mode. It plays a rising chime ("All systems ready") in Ignition once every node
  requests its network and a falling one ("Systems offline") once both networks have gone quiet after use, and
  powers its audio codec from the car's use until both networks sleep ([display.md](display.md)).
- No ignition, door or lock signal in system_full. No low-power mode on any MCU
  ([lifecycle.md](lifecycle.md), "Sleep and wake today").

## The bench constraint

The bench cannot power a node down and up again. Every transceiver stays powered and in normal mode,
and nothing can wake an unpowered ECU from the bus. So the car never shuts down completely, and
SYS-REQ-LIFE-003 (a controllable transceiver goes low-power and serves as a wake source) has nothing
to apply to here. Sleep is emulated instead, and it is defined by what can be observed from outside:

1. **Every CAN network is in NM `bus_sleep`**, read from the wire: blobly_net's NM listener hears no
   NM frame on can_net or on canfd_net for `timeout_ms + wait_sleep_ms`. A node's `nm` shell command
   cannot say so: a shell reply is NM-gated, so in `bus_sleep` it stays queued until the next wake
   (`tools/loom2v/gen_shell.v:174-177`).
2. **No frame on can_net or canfd_net** for a window, on the can_net and canfd_net wires (the CANsub's channels
   2 and 1 in `system_full.blobnet`). NM gating silences only the built nodes. A frame a tool sends
   for a node that is not built is not gated (see the sleep test below).
3. **No cyclic event on eth_net**, if Q6 picks (a) or (b). The DoIP entity still answers, because a DoIP
   tester is a wake source.
4. **mp257_node sends nothing on can_net**, neither its NM frame nor RemoteRequest, and holds no lease.

An ECU manager's Sleep mode is not part of the definition: nothing shows it on the wire. Once
lifecycle step 3 runs the manager on every NM node, a record read after the next wake could say
whether each node reached Sleep. Today no image's manager ever leaves Run.

Current draw is not a measure on the bench. The development boards, their debuggers, LEDs and the
LCD draw far more than any sleep budget.

MCU-level sleep can still be real. Lifecycle step 4 (planned) would put the H735 and the H723 in Stop
mode with a CAN wake, with the transceivers powered as they are now. That does not change the
definition above: a node in Stop mode is silent and in `bus_sleep`.

Every physical wake source gets a bench stand-in: a PowerInput frame from the tester for a door, the
start button, the charge plug or the car moving; blobly_net for cellular (mp257_node's daemon once it exists) and for a
tester. Table A lists them.

## Node roles

The requirements name a node by its **role** in the power concept, never by its name. Nodes with
the same role behave the same way on the bus and in every power mode, so a left and a right door
ECU are both access nodes and one requirement covers both. A node may have several roles. The rest
of this page uses system_full's node names, because system_full has one node for most roles.

| role | what it does in the power concept | how many | in system_full |
|---|---|---|---|
| power master | decides the power mode and sends it; requests each CAN network that the mode or a reason of table C needs; records each wake | exactly one (SYS-REQ-PWR-001) | h735_node |
| gateway | is on more than one CAN network; carries a reason from one network to another and holds a network for a routed diagnostic | any | h735_node |
| access node | reads a door, a handle or a key fob and sends `AccessRequest`; wakes its own network on a local wake | one per door or zone | h723_node |
| start node | reads the start button and sends `StartRequest` | one | h755_node |
| powertrain node | needs its network in Ignition and Driving | any | h755_node |
| charging node | reads the charge plug; needs its network while charging | any | h755_node |
| connected unit | wakes the car for a remote client; requests a network only while a client holds a lease | any | mp257_node |
| Ethernet-only node | is in no CAN NM cluster; sends no cyclic SOME/IP event in ParkedSleep | any | none today |

A node with none of these roles is a plain NM participant. It requests no network of its own and is
kept awake by the other nodes' NM frames.

## The power-mode model

![The vehicle power modes, the transitions between them, and what each mode requests](vehicle-power-modes.drawio.svg)

One node, the **power master**, decides the vehicle power mode. In system_full it is **h735_node**, the
gateway on the H735G-DK:

- it is on every network: can_net (FDCAN1), canfd_net (FDCAN2) and eth_net (Ethernet);
- it already bridges can_net and canfd_net, so it sees both clusters;
- it is the DoIP entity, so every remote diagnostic and update passes through it.

h755_node (the H755, can_net only) is an ordinary participant.

The modes (`ecu/power`):

| mode | meaning | networks |
|---|---|---|
| ParkedSleep | nobody uses the car and nothing needs it | none requested; emulated sleep as above |
| ParkedAwake | parked and locked, awake for a reason of table C, or in the after-run | what the reasons need (tables B and C) |
| Comfort | unlocked or a door open: an occupant may be present; no drive | can_net and canfd_net |
| Ignition | started: powertrain ready, standing | can_net and canfd_net |
| Driving | moving | can_net and canfd_net |

The transitions (`ecu/power`; SYS-REQ-PWR-003 names this table):

| from | trigger | to |
|---|---|---|
| power-on of the master, or its reset in a parked mode | (always) | ParkedAwake, the after-run its only reason, requesting every CAN network; with a reason of table C held then, that reason, every network requested for the wake time |
| a reset of the master in Comfort, Ignition or Driving | (always) | the same mode, the comfort time begun again (Q15) |
| ParkedSleep | a wake source of table A with a reason of table C | ParkedAwake |
| ParkedSleep, ParkedAwake | unlock, or a door opened | Comfort |
| Comfort | a start press | Ignition |
| Ignition | the vehicle moves | Driving |
| Driving | standstill | Ignition |
| Ignition | a start press | Comfort (ignition off) |
| Comfort | locked, or no door, unlock or start press for the comfort time | ParkedAwake: its reasons of table C kept, the after-run once none is left |
| ParkedAwake | no reason of table C left and the after-run elapsed | ParkedSleep |

A start press in Driving is ignored, and so is a lock in Ignition or Driving. The bench has no key,
so "key present" is not a condition on the bench and no key signal is proposed. The comfort time is
60 s on the bench.

**The after-run** is a short ParkedAwake after the last reason ends, the after-run itself not
counted: when it elapses the master goes to ParkedSleep and does not start another. It lets late work
finish (an NvM write, a lamp going off) before the networks are released. The master keeps requesting
each CAN network that is awake when the after-run begins and requests no other, so a reason that
needed no network (a battery check) ends with no network woken. A reason that lasts past Comfort
(charging, a diagnostic session) keeps ParkedAwake after a lock, and the after-run starts when it
ends. Proposed: 5 s on the bench (SYS-REQ-PWR-012).

The after-run that follows power-on, or a reset of the master in a parked mode, is the exception: no network is awake
yet, so it requests every CAN network (table A's A0, SYS-REQ-PWR-004), and every node hears the mode
once after a reset.

**The master's requests** (`ecu/power`, `Master.demand`; tables B and C). The master asks two things
of each CAN network, and its NM reads both ([nm.md](nm.md), `demand`): a *request* wakes the network
and holds it; a *keep* holds it only if it is awake when the keep begins, and wakes nothing.

- Comfort, Ignition, Driving, and the after-run that follows power-on: a request for every network.
- Any other after-run: a keep for every network, which holds exactly those awake as it begins.
- ParkedAwake with a reason: nothing, since the reason's own node requests its network. *Remote*
  starts on the connected unit's own request and *diagnostics* on the master's diagnostic hold, so
  their network is awake already. The charging node
  learns of its reason from the mode frame, so for the wake time after a reason begins (1 s on the
  bench) the master requests that node's networks: the frame reaches the node, and the node holds
  the network from then. On the bench this also stands in for the node's own wake, since the plug is
  a frame to the master and not an input of h755_node. So a charging node that is reset while charging
  does not get its network back on the bench: nothing wakes it again until the plug is pulled and
  put in. In a car its own plug input does.
- Power-on, or a reset of the master in a parked mode: every network for the wake time, whatever else holds, so every
  node hears the mode once even where a reason held then leaves no after-run.
- ParkedSleep: nothing.

**The mode is a frame, not a wire.** There is no terminal 15 on the bench. The master sends the mode
on every network instead, and every other node acts on what it receives. A node takes the mode only
from that frame and never derives it from other signals (SYS-REQ-PWR-007).

- It is sent every 100 ms on each CAN network that is awake, in every mode, ParkedSleep included,
  and a new mode is on the wire within 120 ms of the change (SYS-REQ-PWR-005): the comm thread sends
  an FB's CAN signal cyclically and in no other mode (`tools/loom2v/gen.v:4864-4869`), so a change
  waits for the next cycle, plus the FB's period and the comm thread's pass. NM gating stops it at `bus_sleep`, as it stops every
  other frame.
- It is not an NM frame and keeps no network awake. This is a property of the design, not a
  requirement of its own.
- A node that wakes takes the mode from the next frame it receives. After power-on, or a reset in a
  parked mode, the master starts in ParkedAwake and says so; reset in Comfort, Ignition or Driving,
  it sends the mode it kept (Q15). Either way a participant that kept an old mode is corrected.
- A receiver judges it by a receive deadline of 300 ms, three cycles (`rx_timeout_ms` on the
  system.toml signal), counted only while its network is awake and its reception is on. Past it the
  node keeps the last mode and requests nothing by it (Q7, SYS-REQ-PWR-027).

The mode is also what would let a node's fault-memory operation cycle follow ignition: h723_node uses
`cycle = "power"` today because it receives no ignition (`nodes/h723_node/ecu.toml:203-207`).

The signals (PowerMode and PowerInput are in `system.toml` and `can_net.dbc`, PowerModeE in
`system.toml` and `canfd_net.dbc`, PowerStatus in `system.toml`; the rest are proposed):

| signal | producer | bus, frame, id | cycle | value |
|---|---|---|---|---|
| `PowerMode` | h735_node | can_net, `PowerModeFrame`, 0x110 | 100 ms; received with a 300 ms deadline | bits 0..7 the mode: 0 ParkedSleep, 1 ParkedAwake, 2 Comfort, 3 Ignition, 4 Driving; bits 8..15 the reasons of table C held now: bit 8 charging, bit 9 remote, bit 10 diagnostics |
| `PowerModeE` | h735_node | canfd_net, `PowerModeFrame_E`, 0x112 | 100 ms; received with a 300 ms deadline | the same |
| `PowerStatus` | h735_node | eth_net, SOME/IP event 0x8021 (`PowerStatusEvent`), to the multicast group 239.77.0.1:30490, received by the tester | 1000 ms and on a change, at most one per 100 ms; in ParkedSleep too, since nothing generated can hold an event by the mode (Q6) | built: `compute` u32 LE @0 and `edge` u32 LE @5, the nodes whose NM frames request each network (bit n NM node n, 0..31); `demand` @4 and `keep` @9, what the master asks of its networks (bit 0 can_net, bit 1 canfd_net); `mode` @10; `reasons` @11, as in PowerMode; `wake` u16 LE @12, the newest wake record ("The wake record") |
| `PowerInput` | the tester (a test sends it) | can_net, `PowerInputFrame`, 0x113 | none: sent per request | bits 0..7: 1 open, 2 lock, 3 push, 4 plug, 5 pull, 6 move, 7 stop; bits 8..31: a count of requests |
| `AccessRequest` | h723_node | canfd_net, `AccessRequestFrame`, 0x137 | 100 ms | bits 0..7: 1 unlock, 2 lock (a door or the handle); bits 8..31: a count of requests |
| `StartRequest` | h755_node | can_net, `StartRequestFrame`, 0x111 | 100 ms | a count of start presses |

Two signals carry the mode because a signal on CAN has one producer, one bus and one value field
(`tools/cfgschema/system.v:45`). They have two ids because h735_node's DBC is the merge of can_net's and
canfd_net's, and the merge refuses one id with two names (`tools/dbcmerge/gen.v:72-86`). A route cannot stand in for the canfd_net copy: a route needs can_net
awake, and the canfd_net copy must go out when only canfd_net is awake (S1, before can_net wakes). So h735_node
sends PowerModeE on canfd_net itself, on its comm thread's canfd_net channel and gated by its NM instance on
canfd_net, and will receive AccessRequest there ([multi-node.md](multi-node.md), "A gateway's own CAN
signals are on its comm thread's channels").

A request is a count, not a level. The master reads its inputs on its period and a received signal
keeps only its latest value, so a press shorter than that period would be missed as a level, and two
equal requests in a row would look like one. A request is a change of the count. A frame carries
one 32-bit field because that is what the comm thread sends from an FB (`tools/loom2v/gen.v:4847-4853`).

The master reads a count only while its sender is heard, and what a silence (the sender's network
asleep, its frame timed out) does to the last count depends on whether the request wakes a network
(`ecu/power`, `Count.take`):

- An access request does. The last count heard stands through the silence: the unlock that wakes
  the car is the first count after one and is a request (S1), and an access node that returns with
  the count it had asks nothing. A node that was reset in the silence and returns with that same
  count is not told from one that sent nothing.
- A start press does not, so one made in a silence is old by the time it is heard. Counting starts
  again with the first count heard after the silence.

The first count the master hears from a sender, as after its own reset, and a count back at 0 (the
sender reset), are where counting starts.

The proposed ids are free today. On can_net the DBC uses 0x110 (PowerMode), 0x113 (PowerInput), 0x120, 0x121, 0x123..0x127,
0x129..0x12C, 0x136 and 0x140..0x144; on canfd_net 0x112 (PowerModeE), 0x128 and 0x130..0x135. Both buses
also carry NM at 0x500..0x53F and diagnostics, telemetry, trace and shell frames at 0x7A0..0x7F6.
0x111 is free on can_net and 0x137 on canfd_net. The eth_net event follows GwStatus (0x8020).

**The power master's inputs on the bench.** A frame the tester sends on can_net, PowerInput 0x113,
stands in for every input that has no hardware. It carries one request in bits 0..7 and a count in
bits 8..31, the shape AccessRequest has:

| request | value | stands in for |
|---|---|---|
| open | 1 | an unlock, or a door opened |
| lock | 2 | a lock |
| push | 3 | a start press |
| plug | 4 | the charge plug in: the charging reason of table C, held until pull |
| pull | 5 | the charge plug out |
| move | 6 | the vehicle moves |
| stop | 7 | standstill |

A count that is not 0 and differs from the last one the master took is one request (`ecu/power`,
`StandIn.take`), so a frame sent twice is one request and a test counts up. `PowerInput open` below
means a frame with the request open and a new count. The frame has no cycle: a test sends it, and a
simulated tester does not (blobly_net sends a frame of its own accord only on a cycle). h735_node
receives it while can_net is in `bus_sleep`, since reception is not gated by NM, and the mode it
makes requests the networks. The tester is not an NM node, so its frame wakes nothing by itself.
The requests feed the master's inputs directly, so AccessRequest and StartRequest are exercised
only once hardware stand-ins send them. This is a stand-in: on a real car a door is a local input
on a zone ECU. h735_node's screen has a Start and a Stop button that make the same requests from
the master itself: Start an unlock, then a start press; Stop a start press, then a lock, one per
step (`ecu/power`'s `Button`, [display.md](display.md)). Hardware stand-ins come later: h723_node's
door input (Q10) and h755_node's B1 button on PC13 for start. B1 is PC13 on the H755 board
(`boards/h755zi/board.mk:26`), and h755_node's own points are on PA3, PB14 and PE9
(`nodes/h755_node/ecu.toml`, `[io]`).

## How the power modes and NM fit together

![The power-mode layers, from the master's mode to NM gating, and the NM state machine they drive](vehicle-power-nm.drawio.svg)

The power mode and NM are two layers that meet in one place: a node's requesters.

- **The mode sets requesters, never an NM state.** The master turns the mode into its demand per
  network: a request wakes the network and holds it, a keep only holds it. A receiver requests its own
  network while the mode needs its role (`ecu/power`'s `Received`). NM ([nm.md](nm.md)) decides when
  the network sleeps. A node with no requester set goes to `ready_sleep` and stops sending NM frames.
  The network sleeps `timeout_ms` after the last NM frame on it, then `wait_sleep_ms` in
  `prepare_bus_sleep`.
- **The power-mode frame keeps nothing awake.** It is an application frame. Only NM frames hold a
  network up, and NM gating stops the mode frame with every other application frame at `bus_sleep`.
- **A node's NM frames say whether it requests.** While any of its requesters is set, its NM frames
  lack the ready-to-sleep bit: the power demand, or its keep where that rose while the network was up,
  a request from boot or the shell, the diagnostic hold. A keep wakes nothing: from `bus_sleep` only a
  request, the demand, the hold or another node's NM frame wakes the network. A node still requesting
  past the sleep bound after the master released the network is what SYS-REQ-PWR-020 names.
- **The receive deadline follows NM.** A receiver judges the mode frame by its 300 ms deadline only
  while its network is awake and its reception is on. At `bus_sleep` the deadline pauses, and a wake
  restarts it (REQ-COM-009). A normal sleep is therefore never read as a lost frame, and the last mode
  sent before it, ParkedSleep, asks nothing of a receiver anyway.

**When the master is lost (Q7).** Its NM frames and its power-mode frames stop together. 300 ms after
the last mode frame each receiver keeps the last mode for its functions and releases its request. It
goes to `ready_sleep` and sends no more NM frames. With nobody requesting, the network sleeps by NM's
own timers: with system_full's timings, about 2.4 to 3.5 s after the master went silent (the deadline,
then `timeout_ms` 3000 from the last NM frame, then `wait_sleep_ms` 150). Without the deadline a
receiver would go on requesting by its last mode and hold the network up for ever. When only the mode
frames are lost and the master still requests the network, the network stays awake and the receivers
stop requesting it: in `ready_sleep` they send no NM frame.

**One difference from AUTOSAR.** There, application frames stop at prepare bus sleep. Here they stop at
`bus_sleep`, 150 ms later, so NM gating has one edge ("The timeline of going to sleep").

## Scenarios

Each scenario gives a trigger, a start mode, what wakes, who holds which network and why, an end
state and the bench stand-in. "Holds" means the node requests the network through NM, or holds it
through a diagnostic hold. Scenarios S1 to S3 are the daily cycle; S4 to S10 and S14 are wakes
without a driver; S11 to S13 are faults.

### S1 Approach and unlock

- **Start:** ParkedSleep. **Trigger:** the door handle or the key fob.
- **Wakes:** h723_node takes the input, requests canfd_net and sends its NM frame with the active wake-up bit.
  h735_node wakes passively on canfd_net, reads AccessRequest, sets Comfort and requests can_net.
- **Holds:** h735_node holds can_net and canfd_net (Comfort). h723_node holds canfd_net (doors, lights).
- **End:** Comfort, every network awake.
- **Bench:** `PowerInput open`. h735_node is then the active waker of both networks at once
  (0x11), not h723_node, until h723_node has an input (Q10).

![Approach, unlock and drive](vehicle-power-drive.drawio.svg)

### S2 Start and drive

- **Start:** Comfort. **Trigger:** a start press, then the car moves.
- **Wakes:** nothing new; every network is awake.
- **Holds:** as S1, plus h755_node holds can_net (powertrain ready) in Ignition and Driving.
- **End:** Driving. **Bench:** `PowerInput push` (h755_node's B1 later), then `PowerInput move`. Moving and
  standstill are requests too, because VehicleSpeed is a toy value that is never 0
  (`nodes/h755_node/app/powertrain.v:22`; Q8).

### S3 Stop, park and lock

- **Start:** Driving. **Trigger:** standstill, ignition off, the driver locks.
- **Wakes:** nothing.
- **Holds:** h755_node releases can_net at ignition off; h723_node releases canfd_net at the lock. h735_node holds
  both through the after-run, then releases both.
- **End:** ParkedSleep; every CAN network silent about 3.15 s after the release (timeline below).
- **Bench:** `PowerInput stop`, `PowerInput push` (ignition off: a start press in Ignition), then
  `PowerInput lock`.

### S4 Unlocked, then walked away

- **Start:** ParkedSleep. **Trigger:** unlock, nobody opens a door or presses start.
- **Wakes:** as S1.
- **Holds:** as S1 until the comfort time runs out; then ParkedAwake with the after-run, then released.
- **End:** ParkedSleep. **Bench:** `PowerInput open` and wait out the comfort time (60 s proposed).

### S5 Find my car through mp257_node

- **Start:** ParkedSleep. **Trigger:** a request from the backend (a phone app), over cellular.
- **Wakes:** mp257_node takes a lease, requests can_net and sends 0x514 with the active wake-up bit, then
  a new RemoteRequest token. h735_node and h755_node wake passively. h735_node sets ParkedAwake, reason
  *remote*, waker 0x14.
- **Holds:** mp257_node holds can_net while its lease lasts. h755_node holds can_net while it acts on the
  token (Q2). canfd_net is woken by whatever Q3 decides; option (b) needs h755_node to say it needs canfd_net.
- **End:** ParkedAwake, the after-run over can_net and canfd_net, then ParkedSleep.
- **Bench:** a test sending NM node 0x14's frame (`test/power_modes.lua`) and RemoteRequest; 
  mp257_node's daemon once it exists. The test's NM frame carries a control bit vector of 0x00, so it is a request without
  the active wake-up bit: the master cannot record 0x14 as the active waker from it.

![Find my car through mp257_node](vehicle-power-find-my-car.drawio.svg)

Today h755_node reads RemoteRequest and does not act on it (`nodes/h755_node/ecu.toml:3-4`), and nothing
wakes canfd_net for it.

### S6 Remote climate or remote unlock

- **Start:** ParkedSleep. **Trigger:** a remote request over cellular.
- **Wakes:** can_net, as S5.
- **Holds:** climate needs can_net only: mp257_node (lease) and h755_node (acting). Unlock needs h723_node: canfd_net
  is woken as in S5, and the unlock moves the car to Comfort as S1.
- **End:** ParkedSleep after climate; Comfort after unlock.
- **Bench:** none yet. RemoteRequest carries a token and no service, so find-my-car is the only request
  defined, and nothing acts on it yet. This scenario is why table B lists a reason per network instead
  of waking everything.

### S7 Overnight software update

- **Start:** ParkedSleep. **Trigger:** the backend schedules an update; mp257_node wakes.
- **Wakes:** can_net (mp257_node). mp257_node opens a DoIP connection to h735_node. It needs a tester address
  of its own (0x0E01 proposed, added to h735_node's `testers`): `testers` holds only the bench tester's
  0x0E00 today (`system.toml`, h735_node), and one tester address holds one connection.
- **Holds:** mp257_node holds can_net while leased. The diagnostic hold keeps can_net up during
  h735_node's own programming session. h723_node is reached through the gateway, and that routed exchange
  holds canfd_net (`tools/loom2v/gen_nm.v:364`). h755_node is not routed over DoIP (h735_node's
  `routes = ["h723_node"]`), so mp257_node would flash it over CAN on can_net, under its lease.
- **End:** ParkedSleep after the last ECU resets into its new image. When h735_node itself is updated,
  the power master resets and starts again in ParkedAwake (the transitions table).
- **Rule:** an update never starts in Comfort, Ignition or Driving (SYS-REQ-PWR-026): each of the
  three nodes refuses the programming handoff there with conditionsNotCorrect, and h735_node's DoIP
  diagnostic power mode answers "not ready", where a tester learns it before it tries (Q11).
  h755_node and h723_node go by the last mode they received, which a silent power master does not
  change: a node that last heard Driving refuses until it hears a parked mode or restarts. Until a
  node has received a mode after its own start, up to 100 ms with the master running, it takes
  the car for parked, so a node with no power master on its bus can be updated.
- **Bench:** blobly_net's flash over DoIP; mp257_node's update agent once it exists.

### S8 Workshop tester on DoIP

- **Start:** ParkedSleep. **Trigger:** a tester connects to h735_node on eth_net and activates routing.
- **Wakes:** can_net, through the diagnostic hold of the first request to h735_node's own server that
  opens a session or owes an answer, though no can_net node is needed for it (Q14). canfd_net, through the
  routed hold, when the tester addresses h723_node through the gateway; a route needs the gateway's own
  unlock first (route security level 1, `comm/diagroute/diagroute.v`), which opens a session on
  h735_node, so a routed exchange from a fresh connection wakes can_net too.
- **Holds:** the diagnostic hold, while an exchange is in flight or a non-default session lasts (S3
  timer 5000 ms, `nodes/h735_node/ecu.toml:57`).
- **End:** ParkedSleep after the session ends. **Bench:** blobly_net as the DoIP tester.

### S9 Workshop tester on CAN

- **Start:** ParkedSleep. **Trigger:** a tester on can_net sends a UDS request.
- **Wakes:** nothing today. A CAN diagnostic request is dropped in `bus_sleep`, before it reaches the
  server (`tools/loom2v/gen_diag.v:1195-1227`), and the tester is not an NM node (`system.toml`, node
  `tester_node`). How it wakes the network is Q5.
- **Holds:** the diagnostic hold, as S8.
- **End:** ParkedSleep. **Bench:** blobly_net on the can_net wire.

### S10 Periodic wake: battery check and keep-alive

- **Start:** ParkedSleep. **Trigger:** a timer on h735_node (battery check). mp257_node's keep-alive with its
  backend is on cellular and wakes no CAN network.
- **Wakes:** h735_node alone. A check that needs no other node wakes no network, and the after-run then
  requests none (no network is awake when it begins).
- **Holds:** nothing. A check that finds a reason (a low battery would end remote services) is a
  reason of table C and wakes what that reason needs.
- **End:** ParkedSleep. The check is seen in the wake record read after the next wake (source
  *timer*), or as one PowerStatus event on eth_net.
- **Bench:** a software timer on h735_node, a short period for the test. Under lifecycle step 4 it must
  be an RTC or LPTIM wake, since no software timer runs in Stop mode.

### S11 A node that never releases

- **Start:** ParkedAwake, after the release. **Trigger:** one node keeps requesting its network.
- **Wakes:** nothing; the network never sleeps.
- **Holds:** the stuck node. Its NM frames keep coming without the ready-to-sleep bit
  (`comm/nm/frame.v:58-60`), so it is named by its source id.
- **End:** the power master names the keeper (SYS-REQ-PWR-020) and forces nothing (Q13 a). A
  network neither asked of by the master nor held by a reason's node is judged: once it has been so
  for the sleep bound (SYS-REQ-PWR-016: the network's NM repeat, timeout and wait-sleep times,
  generated as `sig.nm_sleep_ms`, plus 1000 ms; 4350 ms on both networks here), the nodes
  requesting it then, and any that join them while it stays requested, are named, a bit per NM node
  id (`ecu/power` `Keepers`). DID 0x0111 holds can_net's, 0x0112 canfd_net's, each a big-endian u64, read
  in any session. The judgment ends at the first moment nobody requests the network, within the
  bound or past it, so a node that wakes it later (the next unlock, or a wake within the bound after
  everybody let go) is not named, and a judgment that ends within the bound names nobody. The names
  stay until the next judgment ends, so a tester reads last night's keeper the morning after. A held
  reason keeps the networks its own nodes may request (table C) from being judged until it ends:
  can_net for every reason (h755_node charging, mp257_node, the master's diagnostic hold), and canfd_net too
  for diagnostics, since a tester the session lets through the route reaches a node on canfd_net at any
  moment while it lasts (the routed hold, and the routed node's own session). A node keeping canfd_net
  awake for nothing of the session is named once the session has ended and the bound passed. The
  master names itself (0x11) when it keeps a network it released: the shell's `nm req`, a routed
  exchange on canfd_net after the session ended, or a CAN exchange in the default session in flight
  during a judgment.
- **Bench:** blobly_net simulating an NM node that never releases, as the bench projects' workshop
  node does (below).

### S12 A failed wake

- **Start:** ParkedSleep. **Trigger:** mp257_node wakes can_net; h755_node does not join.
- **Wakes:** can_net. A woken node sends an NM frame on entering `repeat_message`; with system_full's
  timings that is one frame. One lost frame, or (under step 4) a wake frame that only woke the MCU,
  would make a healthy node look missing, so a node is missing only after `2 × msg_cycle_ms`
  (SYS-REQ-PWR-021). That does not remove the false report: a passive participant sends that one
  frame and then, in `ready_sleep`, none, so if its frame is lost it is reported though healthy. The
  report is therefore a hint for a tester, never a fault (no DTC).
- **Holds:** mp257_node, until its request times out without a HeadlightState change.
- **End:** ParkedSleep; the master has recorded the missing node. **Bench:** h755_node held in reset.

**Wake validation (proposed).** A wake from Stop mode counts once an NM frame is received within a
validation time after it. A spurious CAN wake falls back to sleep, and the wake record holds only
validated wakes. This matters only once step 4 exists.

### S13 A wake during the sleep sequence

- **Start:** ParkedSleep decided, can_net in `prepare_bus_sleep`. **Trigger:** mp257_node wakes can_net in
  the last 150 ms.
- **Wakes:** can_net: a request or a received NM frame in `prepare_bus_sleep` returns NM to
  `repeat_message` (`comm/nm/nm.v:101-125`).
- **Holds:** mp257_node (lease). The master leaves ParkedSleep for ParkedAwake (SYS-REQ-PWR-022, 023).
- **End:** as S5. **Bench:** blobly_net times the NM frame of node 0x14 into the 150 ms window.

### S14 Charging (optional)

- **Start:** ParkedSleep. **Trigger:** the charge plug.
- **Wakes:** can_net (h755_node).
- **Holds:** h755_node holds can_net while charging; canfd_net sleeps.
- **End:** ParkedSleep after charging and the after-run. **Bench:** `PowerInput plug` and `PowerInput pull`; there is no
  plug.

## Table A: wake sources

![What each wake source wakes, across can_net, canfd_net, eth_net and the gateway](vehicle-power-wake.drawio.svg)

A source acts at one node, which requests its own network (an active wake). The power master then
requests what the mode or the reason needs on the other network. "Wakes" is every CAN network that
ends up awake, and no other may wake (SYS-REQ-PWR-014). A row whose *wakes* waits on an open question
is outside that requirement until the question is answered.

| | source | acts at | wakes | mode | bench stand-in |
|---|---|---|---|---|---|
| A0 | power-on or reset of the master | power master (h735_node) | can_net and canfd_net (the after-run, or the mode a reset kept) | ParkedAwake (power-on); after a reset in Comfort, Ignition or Driving that mode (Q15) | power the board or reset it |
| A1 | door handle, key fob | access node (h723_node, canfd_net) | canfd_net, then can_net | Comfort | `PowerInput open`: h735_node wakes both; an h723_node input later (Q10) |
| A2a | cellular: find my car | connected unit (mp257_node, can_net) | can_net, then canfd_net (Q3) | ParkedAwake (remote) | blobly_net as NM node 0x14; mp257_node's daemon once it exists |
| A2b | cellular: climate | connected unit (mp257_node, can_net) | can_net | ParkedAwake (remote) | none: RemoteRequest has no service field yet |
| A3 | timer: battery check | power master (h735_node) | no CAN network | ParkedAwake (timer) | a software timer on h735_node (proposed) |
| A4a | DoIP tester, to the gateway | gateway (h735_node, eth_net) | can_net, through the diagnostic hold (Q14) | ParkedAwake (diagnostics) | blobly_net over DoIP |
| A4b | DoIP tester, routed to a node on canfd_net | gateway (h735_node, eth_net) | can_net, through the diagnostic hold of the gateway's own unlock (a route needs it, Q14), and canfd_net, through the routed hold | ParkedAwake (diagnostics) while the gateway's session lasts | blobly_net over DoIP |
| A5 | CAN tester | can_net | can_net (Q5) | ParkedAwake (diagnostics) for a session at the master; the mode unchanged for one at another node | blobly_net on the can_net wire |
| A6 | charge plug (optional) | charging node (h755_node, can_net) | can_net | ParkedAwake (charging) | `PowerInput plug`: h735_node wakes can_net for the wake time, and h755_node holds it from then |

eth_net has no NM (`comm/nm_udp` exists but is not generated). On the bench it is always up, so no source
"wakes" it; a DoIP tester or mp257_node reaches h735_node through it at any time.

## Table B: what keeps each network awake

Who requests which network in which mode, and why, by role, with system_full's node after it. A node
whose role is not listed for a network does not request it in that mode; it is kept awake passively
by the others' NM frames.

| mode | can_net | canfd_net | eth_net |
|---|---|---|---|
| ParkedSleep | nobody | nobody | no cyclic event (Q6); DoIP answered |
| ParkedAwake | the node that owns each reason of table C; the power master (h735_node) during the after-run if can_net is awake when it begins; the diagnostic hold | the power master (h735_node) while a reason needs a node on canfd_net; the power master during the after-run if canfd_net is awake when it begins; the gateway's routed-DoIP hold | events as the mode says |
| Comfort | the power master (h735_node) | the power master (h735_node); the access nodes (h723_node: doors, lights) | every event |
| Ignition | the power master (h735_node); the powertrain nodes (h755_node) | the power master (h735_node); the access nodes (h723_node) | every event |
| Driving | the power master (h735_node); the powertrain nodes (h755_node) | the power master (h735_node); the access nodes (h723_node) | every event |

A connected unit (mp257_node) requests a network only while it holds a lease, in any mode (decided). Otherwise it joins NM
passively: a passive wake of can_net does not make it hold the network. What its passive wake sends is
Q9.

## Table C: stay-awake reasons in ParkedAwake

The closed list of reasons ParkedAwake may have. Each starts and ends on evidence the master can see.
The master requests a network only where the reason's own node does not request it (SYS-REQ-PWR-011).

| reason | starts on | ends on | who requests |
|---|---|---|---|
| power-on | the master's power-on, or its reset in a parked mode | at once: the after-run follows | the power master (h735_node), the after-run |
| remote | an NM frame from 0x14 without the ready-to-sleep bit | no such frame from 0x14 for `timeout_ms`, or one with the bit | the connected unit (mp257_node, can_net); the node acting on the request (h755_node, can_net); canfd_net as Q3 decides |
| timer | the master's timer | the check done | nobody, unless the check finds a reason |
| diagnostics | the master's diagnostic server engaged: a non-default session opened, or an answer owed after a responsePending, over DoIP or CAN | the session back to default and nothing owed (`comm/diag/diag.v`, `engaged`) | the master's diagnostic hold; canfd_net the routed hold |
| charging | the plug | the plug removed, or charging done | the charging node (h755_node, can_net) |
| the after-run | the last other reason ends, or Comfort ends with no other reason | its time elapses; then ParkedSleep, never a second after-run | the power master (h735_node), each network awake when it began |

The master sees *remote* through its NM: comm/nm keeps, per remote node, whether its last NM frame
requested the network and when it was heard, and the comm thread publishes the nodes that request
now, h735_node itself included while it requests, as a node-internal signal, `NmHeard` ([nm.md](nm.md),
`requesters`), which the PowerMaster FB reads. The reason holds while node 0x14's bit is set. Its NM on canfd_net publishes canfd_net's requesters as
`NmHeardE` the same way, which the master sends in PowerStatus.

It sees *diagnostics* from its own diagnostic server: the comm thread counts the passes the server
is engaged — a non-default session open, or an answer owed after a responsePending — into
`DiagEngaged` ([diagnostics.md](diagnostics.md), `[uds] engaged`), and the reason holds while the
server is engaged or the count has moved since the master's last activation, so an engagement
shorter than its 20 ms period is seen too. A route needs the gateway's own unlock, which opens a
session, so a tester reaching h723_node through the gateway is the reason while that session lasts;
the route itself is kept for the tester's connection past the gateway's S3
(`comm/diagroute/diagroute.v`), and a routed exchange after the session ended holds canfd_net but is no
reason. An exchange in the default session (a
read, a multi-frame answer) is not: it still holds can_net while it is in flight, but the mode does
not change for it, so a periodic identity read wakes no after-run. A diagnostic session at another
node (a CAN tester at h755_node, table A's A5) holds that node's network, which h755_node does itself, but
is no reason the master sees: the mode stays as it was.

**Table B's answer to Q1.** No participant requests its network from boot. Each requests it only
while table B gives it a reason, and the power master requests what the mode needs, from power-on
by its start mode, ParkedAwake, until its after-run ends in ParkedSleep. Each node's request is
its NM `demand` ([nm.md](nm.md)), a node-internal signal, `NmDemand`, that an FB writes: the
master's as "The master's requests" says; h755_node's and h723_node's from the mode frame they receive, by
their roles (`ecu/power`, `Role.needs`): h755_node's PowertrainCtrl requests can_net in Ignition and
Driving, and while the frame carries the charging reason; h723_node's AccessNode canfd_net in Comfort,
Ignition and Driving. A node that has not
received the mode requests nothing, and a node requests by the mode only while the power-mode frame
is current: past its receive deadline it keeps the last mode for its functions and requests nothing by
it (Q7, `ecu/power`'s `Received`).

**The bench keeps the car awake with a tester.** The bench projects (`test/diag_bench.blobnet`,
`test/doip_bench.blobnet`, `test/rx_faults.blobnet`, and can_net in `system_full.blobnet`) simulate
a workshop node: an NM node at 0x53F (NID 0x3F, an id no ECU has) that requests each network it is on
every cycle, Q5's option (a). Every node wakes on its frame and sends its application frames, so a
test needs no wake step first. Without it both networks fall silent about 7.8 s after the master's
power-on, or its reset in a parked mode (measured on the bench): the 5 s after-run, then the timeout counted from the master's last NM
frame and `wait_sleep_ms`.

## The gateway: coordinating sleep across can_net and canfd_net

**Today.** h735_node runs one NM instance per cluster: `[nm]` on can_net and a `[[nm_bus]]` on canfd_net, both
as node 0x11 ([nm.md](nm.md), "A gateway on several clusters"). Each is requested as the power master
asks ("The master's requests"), and `nm req` / `nm rel` act on both. A route onto a bus waits for that bus's instance to be awake and never
wakes it. A DoIP exchange routed to h723_node holds canfd_net. Sleep is not bridged: waking one cluster does
not wake the other.

**Proposed: the power master coordinates by demand.** h735_node requests a network while the mode or an
active reason needs a node on it (tables B and C). A reason that arises on can_net and needs h723_node
wakes canfd_net because the master requests it, not because can_net is awake (SYS-REQ-PWR-015). A passive
wake of one network with no reason the master recognises wakes nothing else. The master sends
ParkedSleep on it, and it sleeps again after its timeout. The master records each wake: the source,
and for an NM wake the node that set the active wake-up bit (SYS-REQ-PWR-018).

### The wake record

Built. Each NM instance of h735_node counts its network's wakes and names the latest one's active waker
(`nm_wakes`, [nm.md](nm.md)): h735_node when it woke the network, else the node whose NM frame first
carried the active wake-up bit, none while no frame has. The master names a wake its node made by
its demand and the reasons it holds as it sees the count move (`ecu/power` `own_source`), and
records the wakes it has seen once an activation sees no count move and each has a named waker, or
after an NM message cycle with none (`WakeTaker`, SYS-REQ-PWR-018):

| source | code | when |
|---|---|---|
| power-on (A0) | 1 | h735_node's demand woke it within the wake time of power-on |
| access (A1) | 2 | h735_node's demand woke it in Comfort, Ignition or Driving |
| remote (A2) | 3 | the connected unit (NM node 0x14) woke it |
| diagnostics (A4, A5) | 5 | h735_node woke it, not for its demand, with the diagnostics reason held (a session open or an answer owed): its diagnostic or routed hold |
| charging (A6) | 6 | h735_node's demand woke it with the charging reason held |
| network | 7 | another node woke it, for no reason the master holds |
| node | 8 | h735_node woke it for no reason the master holds (its shell's `nm req`, or a diagnostic exchange that opens no session) |

4 is the timer's (A3) once it exists. Networks recorded together with one waker and source are one
record, and records go in the order their wakes were seen. The
last four are DID 0x0110 (SYS-REQ-PWR-019), readable in every session, so a read wakes nothing: eight
bytes, the newest record first, two bytes each. The first byte holds the networks woken (bit 4
can_net, bit 5 canfd_net) and the source (bits 0..3); the second the active waker's NM node id, 0 for
none, so a wake by NM node 0 reads as none. A record of 0000 is empty. PowerStatus on eth_net carries the newest
record as `wake`, so a listener there sees each wake without asking.

**Releasing together.** When the master releases both networks at the end of the after-run, it
releases them together. With the same timings on both clusters, and nothing else requesting either
network, they fall silent within one NM message cycle of each other (SYS-REQ-PWR-017). A node that
keeps requesting one of them (S11) keeps that one awake, as it should. This is the job AUTOSAR gives the NM coordinator; here it is the
master's.

**Four ways to wake canfd_net for find-my-car (Q3):**

| option | what happens | cost |
|---|---|---|
| (a) coordinator bridging | the gateway requests canfd_net while some OTHER node on can_net sends NM frames without the ready-to-sleep bit, and the other way round; it releases both together once every remote node is ready to sleep | wakes canfd_net for every can_net reason, which SYS-REQ-PWR-014 as drafted forbids; needs comm/nm to know which remote nodes request (table C's note). The naive form, requesting canfd_net while can_net is awake, never ends: `awake()` holds in every state but `bus_sleep`, and the gateway's own NM frames keep both networks from timing out |
| (b) demand per reason | the master requests canfd_net while a reason needs h723_node; h755_node holds can_net while it acts | the master needs a demand it can see. RemoteRequest carries only a token, and HeadlightCmd is sent every 100 ms whether or not h755_node acts, so neither says "canfd_net needed". It needs h755_node to state it: a signal such as `NetworkRequest` to the master, or a PN bit in h755_node's NM frame |
| (c) partial networking | mp257_node (or h755_node) sets a PN bit for *lighting* in its NM frame; the gateway forwards the demand onto canfd_net; a node outside the partial network ignores a wake for it | `comm/nm` carries PN bits and `pn_demanded` exists (`comm/nm/frame.v:110-114`), but no generated code reads it and nothing filters wakes on it; with h723_node the only NM node on canfd_net besides the gateway it buys nothing on the bench yet |
| (d) Car Wake Up | the acting node sets AUTOSAR NM's Car Wake Up bit in its NM frame; the gateway wakes every network | the standard answer for "wake the whole car"; wakes canfd_net for every such request, like (a); comm/nm has no such bit |

Partial networking emulates a selective-wake transceiver in software. It is the option for a car where
one network carries functions that wake separately. Whether it is in scope is Q4.

## The timeline of going to sleep

![Park and lock, to every network silent, with system_full's NM timings](vehicle-power-sleep-timeline.drawio.svg)

can_net and canfd_net both use `msg_cycle_ms` 1000 and `timeout_ms` 3000 (`system.toml`, `[bus.*.nm]`);
`repeat_ms` 200 and `wait_sleep_ms` 150 are system.toml's defaults (`tools/cfgschema/system.v:40-41`).
A node in `ready_sleep` counts the timeout from the last NM frame on the bus, its own included, then
spends `wait_sleep_ms` in `prepare_bus_sleep` (`comm/nm/nm.v:145-167`). In `repeat_message` a node
sends on entry and then every `msg_cycle_ms`, so a release during `repeat_message` can be followed by
one more NM frame up to `repeat_ms` later, but only where `repeat_ms` exceeds `msg_cycle_ms`. With
system_full's timings it cannot, so a network is silent at most 3.15 s after the last demand ends. The
proposed bound (SYS-REQ-PWR-016) is `repeat_ms + timeout_ms + wait_sleep_ms + 1000 ms`, 4350 ms here.
The 1000 ms is a fixed margin for comm passes and observation; it does not scale with `msg_cycle_ms`.
With the 5 s after-run, a lock leads to silence in at most 9.35 s.

Application frames go on through `prepare_bus_sleep` and stop at `bus_sleep`. In AUTOSAR they stop at
`prepare_bus_sleep` (silent communication). The difference is 150 ms of application frames here, kept
deliberately: NM gating has one edge, `bus_sleep`.

## What exists and what each piece needs

| piece | exists | needs |
|---|---|---|
| `comm/nm` | the state machine; `request`, `release`, `hold` and the power `demand`, three requesters none of which overrides another; the demand's `keep`, which holds a network that is up and wakes none; the CBV with the active wake-up and ready-to-sleep bits; PN bits carried; per remote node, whether its last frame requested the network and when it was heard (`requesters`), and whether this node requests it (`requesting`); the network's wakes and the latest one's active waker (`wakes`) | PN filtering if Q3 picks (c) |
| generated NM | `[nm]` and `[[nm_bus]]`, a boot request (default true), `nm req/rel` on a shell; `[nm] demand` (system.toml `nm_demand`): each instance requested while its bit of a signal an FB writes is set (a CAN signal it sends, or a node-internal one, whose `keep` field keeps the instances that are up), in place of the boot request: h735_node's, h755_node's and h723_node's by `NmDemand` (tables B and C); `[nm]` and each `[[nm_bus]]`'s `requesters` (system.toml `nm_requesters`, one signal per cluster): the nodes requesting that network, this node included while it requests it, published for an FB, h735_node's `NmHeard` (can_net) and `NmHeardE` (canfd_net); `[nm]` and each `[[nm_bus]]`'s `wakes` (system.toml `nm_wakes`): that network's wakes and their active waker, h735_node's `NmWoke` and `NmWokeE`; with a demand, each instance's NM part of the sleep bound as `sig.nm_sleep_ms` | an input node (h723_node's AccessRequest, h755_node's StartRequest) raising its demand before it sends, since its frames are NM-gated |
| ECU manager, lifecycle step 3 | planned: `network_busy = g_nm.awake()`, `diag_active` ([lifecycle.md](lifecycle.md)) | on a gateway, `network_busy` from every NM instance, since canfd_net can be awake while can_net sleeps (S1, A4b); the `wakeup` flag fed from the recorded wake source; a record of reaching Sleep, read after the next wake |
| low power, lifecycle step 4 | planned: H735/H723 Stop mode with a CAN wake, then the H755 | wake validation (S12); an RTC or LPTIM wake for the timer (S10) |
| gateway coordination | one NM instance per cluster; routes wait for their bus; a routed DoIP exchange holds canfd_net; a gateway FB's own CAN signals on its primary bus and on the buses it routes on, each sent on that bus's channel and gated by the NM instance there; the master's request per network | the master's request for a reason whose node is on another network (Q3); release of both networks together; a received frame with a COM receive check (a deadline, E2E) on canfd_net: the check runs on can_net only, so AccessRequest is received there without one |
| power master | `ecu/power`: the modes, the after-run, the comfort time, its request and keep per network; h735_node's PowerMaster FB sending the mode and the reasons held as PowerMode on can_net and PowerModeE on canfd_net, and with its demand and each network's requesters as PowerStatus on eth_net; its inputs from the bench stand-in PowerInput; the remote reason from `NmHeard`, the diagnostics reason from `DiagEngaged` (`[uds] engaged`); the mode kept across a reset, `PowerKept`; the wake record from `NmWoke` and `NmWokeE`, read at DID 0x0110; the keepers of a network it released, read at DIDs 0x0111 and 0x0112 (SYS-REQ-PWR-020); whether the mode is a parked one, `PowerReady` (`[uds] ready`), which refuses the programming handoff and answers DoIP's diagnostic power mode | a diagnostics reason for a session at another node (A5 at h755_node) and for a route that outlasts the gateway's session; the inputs' own frames (AccessRequest, StartRequest) |
| receivers | h755_node's PowertrainCtrl and h723_node's AccessNode request their network by the mode while the power-mode frame is current, and keep the last mode past its 300 ms deadline (`ecu/power`'s `Received`, Q7); both refuse the programming handoff while that mode is not a parked one (`PowerReady`, `[uds] ready`); the deadline from system.toml's `rx_timeout_ms` | each node's functions by the mode; h735_node holding its cyclic events in ParkedSleep (Q6 a), which no generated code can do today; h755_node stating that it needs canfd_net, if Q3 picks (b) |
| DoIP | diagnostic power mode (0x4003) answered "not ready" outside the parked modes at h735_node (`[uds] ready`, Q11) | a tester address for mp257_node (S7) |
| mp257_node daemon | planned (designed outside this repository): to send RemoteRequest 0x121 and read HeadlightStateFrame_C 0x136 as NM node 0x14 (`system.toml`, node `mp257_node`, `built = false`) | an active NM request only while a client holds a lease, and the ready-to-sleep bit in every NM frame it sends otherwise, `repeat_message` included, since the master reads a frame without it as the remote reason; no frame on can_net, RemoteRequest included, while its NM is in `bus_sleep`; its NM wake before a new token; 8-byte NM frames, since `comm/nm_can` drops shorter ones (`comm/nm_can/module.v:52-62`) |
| blobly_net | reads NM per wire (state, keepers, who woke the bus); simulates an NM node it can release and request | the system sleep test below; an NM frame with the active wake-up bit for a simulated node (its control bit vector is always 0x00 today) |

## The system-level sleep test (planned)

A blobly_net test on the bench, `examples/system_full/test/vehicle_sleep.py` (planned, not written). It
runs over a project of its own, `examples/system_full/test/vehicle_sleep.blobnet` (planned), with both
CAN wires and eth_net. That project leaves out `system_full.blobnet`'s simulation of the tester_node: the
tester sends HostLedFrame 0x127 every 100 ms on can_net, it is not an NM node, and nothing gates a
simulated node, so can_net would never be silent. It leaves out the bench projects' workshop node too,
which keeps both networks awake. The test reads NM through blobly_net's NM listener
(state per wire, the keepers, the node that woke the bus). It asserts:

1. **Park and lock to silence.** From Comfort, `PowerInput lock`: can_net and canfd_net carry no frame from the
   after-run plus the sleep bound on; no cyclic event on eth_net for a window after that.
2. **Each wake wakes exactly its networks.** For each row of table A that has a stand-in and no open
   question: from ParkedSleep, act the source, then check which wires carry NM frames within
   `2 × msg_cycle_ms`, against the row's *wakes* column. A2a is blobly_net simulating NM node 0x14.
3. **The keeper is named.** blobly_net simulates an NM node that never releases; the master reports
   it, and blobly_net's keepers name the same node.
4. **A wake during the sleep sequence** (S13) returns the network to awake and the mode to
   ParkedAwake.
5. **The wake record.** Read over DoIP (a read in the default session holds no network and wakes
   none, `comm/diag/diag.v:451`), it names each wake's source, and for an NM wake its active waker. With the PowerInput stand-in the
   waker of A1 and A6 is h735_node (0x11). A2a's waker can be checked only once blobly_net sends the
   active wake-up bit.
6. **The mode on the wire.** PowerMode on each awake wire every 100 ms, the new mode within 120 ms of
   each PowerInput request, and every transition of the transitions table driven through PowerInput. After a
   reset of h735_node in a parked mode, ParkedAwake; in Comfort, Ignition or Driving, that mode.
7. **Who requests, per mode.** In each mode, the NM frames without the ready-to-sleep bit come from the
   nodes table B lists and from no other, h735_node's 0x511 included.
8. **Released together.** The two wires fall silent within `msg_cycle_ms` of each other.
9. **A missing node is reported.** h755_node held in reset, then a wake of can_net: the master reports
   h755_node.
10. **No update while driving.** A programming session requested in Comfort, Ignition and Driving is
    refused.

| requirement | check |
|---|---|
| SYS-REQ-PWR-001 | syscheck (analysis): one power master named |
| SYS-REQ-PWR-002, 003 | `ecu/power`'s unit tests (the mode machine); step 6 on the wire |
| SYS-REQ-PWR-004 | `ecu/power`'s unit tests (the start); `power_modes.lua`'s halt test, a reset of h735_node in Ignition on the bench; step 6 |
| SYS-REQ-PWR-005 | step 6 |
| SYS-REQ-PWR-006 | step 6, on eth_net (needs Q6) |
| SYS-REQ-PWR-007 | review of each receiver's FB |
| SYS-REQ-PWR-008, 009, 010, 011, 012 | step 7 (012: step 1's after-run) |
| SYS-REQ-PWR-013 | step 2, the rows with no mp257_node lease |
| SYS-REQ-PWR-014, 015 | step 2 |
| SYS-REQ-PWR-016 | step 1 |
| SYS-REQ-PWR-017 | step 8 |
| SYS-REQ-PWR-018, 019 | step 5 |
| SYS-REQ-PWR-020 | step 3 |
| SYS-REQ-PWR-021 | step 9 |
| SYS-REQ-PWR-022, 023 | step 4 |
| SYS-REQ-PWR-024 | step 1 |
| SYS-REQ-PWR-025 | step 1, on eth_net (needs Q6) |
| SYS-REQ-PWR-026 | step 10 |
| SYS-REQ-PWR-027 | `ecu/power`'s unit test (the rule); `test/power_modes.lua` (the master halted in Ignition: both networks sleep by NM once the receivers stop requesting) |

Table B is built for the participants (h755_node, h723_node) and for the master, which has its inputs
through the bench stand-in. The reasons of table C but charging, remote and diagnostics are not built, nor is a request by
the master for a reason whose node is on another network than the reason's own.

## Open questions

**Q1. Should every can_net and canfd_net node keep requesting its network from boot?** Decided: (b), with
the bench kept awake by a simulated workshop NM node (table B). loom2v defaults
`[nm] request` to true, and sysgen writes no `request` key (`tools/sysgen/main.v`), so every built NM
node requests from boot. Options: (a) keep it, and let the shell release; canfd_net then never sleeps,
because h723_node has no shell. (b) `request = false` everywhere, and requests at run time by table B
(proposed). (c) `request = false` on participants only, the master requesting from boot until it
decides ParkedSleep. Under (b) and (c) the existing system_full bench tests, which read cyclic frames
from boot, see traffic only for the after-run after power-on (A0). Each would need a wake step first (a
`PowerInput open`), or a bench car mode that keeps every network requested (Q12).

**Q2. What does the receiver of RemoteRequest do, and when is it built?** Options: (a) now: after a
reset h755_node adopts the first token it hears without acting on it, and acts on every later new token;
it holds can_net while it acts. (b) With the remote-services step, when RemoteRequest gets a service
field. Either way: a token h755_node receives while its NM is in `bus_sleep` (reception is not gated)
should not be acted on before can_net is awake, or h755_node, not mp257_node, becomes the active waker.

**Q3. How is canfd_net woken for find-my-car?** (a) coordinator bridging in the gateway, (b) the master
requests canfd_net for the reason, given a demand from h755_node, (c) partial networking, (d) Car Wake Up. The
table under "The gateway" compares them.

**Q4. Which scenarios are in scope for the bench, and is partial networking?** A proposal: S1–S5, S8,
S11 and S13 first; S6 and S7 with the remote services and the update agent; S9 after Q5; S10 and S14
later. Partial networking once a network carries more than one function cluster.

**Q5. How does a CAN tester wake can_net?** It is not an NM node, and a CAN diagnostic request is dropped
in `bus_sleep`. Options: (a) the tester sends an NM frame from a reserved node id, such as
0x3F (alive 0x53F); (b) a request to a node's own diagnostic id is a wake: the first is dropped, the
node wakes, the tester repeats; (c) on this car a tester wakes it over DoIP only; (d) the tester sends
an NM frame with the Car Wake Up bit.

**Q6. Does eth_net sleep?** Decided: (a). A node on eth_net alone has no NM and no lifecycle, and Ethernet has no bus wake on the bench.
Options: (a) the PowerStatus event carries the mode, and the nodes on eth_net hold their cyclic events in
ParkedSleep (proposed); (b) UDP NM on eth_net (`comm/nm_udp`), as its own phase; (c) eth_net never sleeps on
the bench. SYS-REQ-PWR-006 and 025 assume (a) or (b). Of (a), the event is built: `PowerStatusEvent`
goes to a multicast group that the bench tester joins. Holding the cyclic events in ParkedSleep is not: nothing generated can hold
an event by a signal, so `GwStatus` and `PowerStatusEvent` itself go on.

**Q7. What does a node do when the power-mode frame stops?** Decided and built: (b), with the frame's
receive deadline as its bound. A receiver judges the frame by a 300 ms deadline, three cycles,
counted only while its network is awake and its reception is on (`rx_timeout_ms` on the system.toml
signal, lowered into each reader's rx `[[frame]]` and its `status`). Past it the node keeps the last
mode for its functions, so a moving-car function never falls to a parked mode on a lost frame, and
stops requesting its network by the mode (SYS-REQ-PWR-027). NM does the rest: the network stays up
while another node requests it, and sleeps its NM timeout and `wait_sleep_ms` after the last request
ends, so a master back within about 2.5 s rides through, and a later one wakes the networks with its
own start (SYS-REQ-PWR-004). The kept mode lasts until the next frame, through a bus sleep too;
forgetting it at a wake belongs to lifecycle step 3. No DTC is set for the lost frame. The options
were: hold the last mode for three cycles, then (a) treat the car as ParkedAwake, or (b) keep the last
mode while its own network is awake.

**Q8. What tells Ignition from Driving on the bench?** Decided: the stand-in's `move` and `stop`
requests. VehicleSpeed is never 0 today; a speed that follows a stand-in input was the other option.

**Q9. What does mp257_node's NM send on a passive wake?** Decided: it requests can_net only while a
client holds a lease and otherwise joins passively. Open: whether a passive wake sends a
repeat-message frame, as comm/nm does (with system_full's timings one frame, since `repeat_ms` 200 is
under `msg_cycle_ms` 1000; `comm/nm/nm.v:129-137`), and whether it uses system.toml's NM timings. Its
frames must be 8 bytes either way.

**Q10. Where are the door and the start button?** h723_node's B1 (PC13) already forces SteeringAngle
(`nodes/h723_node/app/front_zone.v:40-46`), and the H723 has no second button. Options: another pin on
h723_node, a long press on PC13, or the tester's PowerInput frame for now (built).

**Q11. What does DoIP's diagnostic power mode answer?** Decided and built: "not ready" in Comfort,
Ignition and Driving (`[uds] ready`). Options: "ready" in every
mode, or "not ready" in Comfort, Ignition and Driving, which is how a tester would learn of
SYS-REQ-PWR-026 before it tries.

**Q12. Is there a second axis?** Production cars keep a car mode beside the power mode (normal,
transport, factory, workshop) that changes which wakes count. A workshop mode is one answer to Q1's
bench tests. Out of scope for this draft unless asked for.

**Q13. Does the master only report a node that never releases, or force sleep?** Decided: (a). ParkedAwake has no
maximum today. Options: (a) report only (as drafted); (b) a maximum per reason and for ParkedAwake as a
whole, after which the master announces ParkedSleep and every participant releases on the mode frame,
a diagnostic session excepted or bounded too.

**Q14. Should a DoIP exchange with the master's own server hold can_net?** Today it does, through
h735_node's diagnostic hold, though no can_net node is needed. Options: (a) keep it, and say so (table
A's A4a); (b) a DoIP exchange at the master holds no CAN network. Either way a read in the default
session is answered with no hold, so reading the wake record over DoIP wakes nothing.

**Q15. What happens when the master resets while the car moves?** Decided: (a), built. The master
keeps the mode across a reset in RAM that a reset leaves alone (h735_node's `PowerKept`, a retained
signal, [nvm.md](nvm.md)): reset in Comfort, Ignition or Driving, it starts in that mode with the
comfort time begun again, so its first frame carries the mode and no receiver sees a parked one.
Reset in a parked mode, or powered on, it starts in ParkedAwake (SYS-REQ-PWR-004). A supply dip that
clears the RAM counts as a power-on. The bench stand-in's levels (moving, the charge plug) are kept
with the mode, since they stand for inputs that a reset does not change. Before, a reset master
started in ParkedAwake and could not tell Ignition or Driving by itself, so both networks fell silent
after the after-run while the car moved. The options were: (a) keep the mode across a reset; (b) hold
the master's requests after a reset until an input confirms the mode; (c) each node that must stay
up while the car moves reads an ignition input of its own, as production cars do.

## Requirements

The draft requirements are `SYS-REQ-PWR-*` in [`requirements/system.toml`](../requirements/system.toml),
beside the other system requirements. They name roles and networks by kind, never a node or a
network of system_full; tables A, B and C allocate them to system_full. All are `draft` and QM.
SYS-REQ-PWR-002 and 003 are verified by `ecu/power`'s unit tests. 004, 020, 026 and 027 are covered
by `power_modes.lua`, which passed on the bench on 2026-12-15 (`requirements/verifications.toml`); the
trace counts it pending, since it runs no bench test. The others are uncovered: they are
listed in `requirements/gaps.toml` until a verification links to them. None derives from SYS-REQ-NM-001 or
SYS-REQ-LIFE-002, which are agreed and verified; a draft child would undo that.

| id | what |
|---|---|
| SYS-REQ-PWR-001 | the configuration names one power master |
| SYS-REQ-PWR-002 | the five modes |
| SYS-REQ-PWR-003 | the mode changes only by the transitions table |
| SYS-REQ-PWR-004 | the master starts in ParkedAwake after power-on, and keeps a mode in use across a reset |
| SYS-REQ-PWR-005 | the mode sent on every awake CAN network, 100 ms, a change within 120 ms |
| SYS-REQ-PWR-006 | the mode published on every SOME/IP network, cyclically outside ParkedSleep (assumes Q6 a) |
| SYS-REQ-PWR-007 | a node takes the mode only from the mode frame |
| SYS-REQ-PWR-008 | the master requests no network in ParkedSleep |
| SYS-REQ-PWR-009 | a node requests a network only for a wake source or a reason its role has |
| SYS-REQ-PWR-010 | every CAN network requested in Comfort, Ignition and Driving |
| SYS-REQ-PWR-011 | in ParkedAwake the master requests only what table C's reasons need |
| SYS-REQ-PWR-012 | the after-run |
| SYS-REQ-PWR-013 | a connected unit requests a network only under a lease |
| SYS-REQ-PWR-014 | a wake source wakes exactly the networks table A lists for it |
| SYS-REQ-PWR-015 | a reason on one network wakes the other network it needs |
| SYS-REQ-PWR-016 | silence within `repeat_ms + timeout_ms + wait_sleep_ms + 1000 ms` of the last demand |
| SYS-REQ-PWR-017 | networks released together fall silent together |
| SYS-REQ-PWR-018 | each wake's source and active waker recorded |
| SYS-REQ-PWR-019 | the last wakes readable over UDS |
| SYS-REQ-PWR-020 | a network awake past the bound names its keepers |
| SYS-REQ-PWR-021 | a node that does not join a wake is reported |
| SYS-REQ-PWR-022 | a wake during the sleep sequence returns the network to awake |
| SYS-REQ-PWR-023 | ... and the master to the source's mode |
| SYS-REQ-PWR-024 | no CAN frame in ParkedSleep once the bound has elapsed |
| SYS-REQ-PWR-025 | no cyclic SOME/IP event in ParkedSleep (assumes Q6 a or b) |
| SYS-REQ-PWR-026 | no programming session in Comfort, Ignition or Driving |
| SYS-REQ-PWR-027 | a lost power-mode frame ends the request it made, the mode kept |

Deliberately not requirements yet: that the mode frame keeps no network awake (a property of the
design), the comfort time (a row of PWR-003's table), wake validation (step 4) and a maximum time
awake (Q13). SYS-REQ-PWR-014 as drafted rules out bridging (Q3 a and d); if Q3 picks either, PWR-014
changes with it. PWR-006 and 025 assume Q6 (a), PWR-025 also (b). The test above maps each
requirement to its check. See [traceability.md](traceability.md).
