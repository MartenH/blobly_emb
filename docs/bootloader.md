# Bootloader — design + build log

> Status (2026-07-16): **P1–P3 + P5 BENCH-VERIFIED on the H755; P4 (atomic activation) pending.**
> 2026-10-03: the **app-side handoff** is generated from config (`[boot]`, below — "App → boot,
> as built"), and the boot manager is ONE platform program built per node ("One boot manager,
> every node", below): every `system_full` CAN node — h755_node (H755), h735_node (H735), h723_node (H723)
> — runs behind its own. Bench run pending (`examples/system_full/test/boot_bench.sh`).
> 2026-10-04: **the DoIP binding** (REQ-BOOT-019, "The DoIP binding", below): a `[doip]` node's
> bootloader is its DoIP entity too, so h735_node is field-updatable over DoIP as well as CAN. Bench
> run pending (`boot_bench.sh h735_node-doip`).
> 2026-12-27: **an application that cannot start** is held back after three failed starts in a row (REQ-BOOT-021, "An
> application that cannot start", below). Run on the simulated board, bench run pending.
> The chain runs on real silicon: header-verified jump, CAN reflash + torn-image
> recovery, S3/return-to-app session timers, and full asymmetric authenticity —
> Ed25519 image signatures verified on the CM7 (no heap) + a 0x29 session gate
> backed by the STM32H7 hardware TRNG. flash.c is silicon-proven. See the bench
> logs at the bottom. Crypto lives in `bcrypto/` (SHA-512 + Ed25519, RFC-vector
> verified); signing is host tooling (`tools/mkimage --sign`, `examples/keys`).

## Goal

In-field application update over the diagnostic transports, unbrickable at every step.
**CAN (ISO-TP) is the first transport binding; nothing in the design may close the door
on Ethernet (DoIP)** — the same rule the trace dump already lives by: end-of-stream and
structure live in the FORMAT and the SERVICES, never in a transport's timing or framing.

## Shape: a small immutable boot manager + the blobly stack it already has

Two pieces, not one:

```
flash ┌────────────────┬──────────────────────────────────────────┐
      │ boot (≤32 KB)  │ application image(s)                     │
      │ never updated  │ [header | vectors | code ...]            │
      │ in the field   │ header: magic, length, crc, version, ... │
      └────────────────┴──────────────────────────────────────────┘
```

- **boot** — a bare-metal V freestanding image (no ThreadX, one superloop: exactly the
  shape `examples/h735_app` already proves). It owns the boot decision, the flash
  driver, and the programming session. Small enough to review, boring enough to never
  touch again (REQ-BOOT-008: the app-update flow cannot write its region).
- **application** — any blobly image as built today, plus an **image header** the build
  emits and the boot manager verifies.

Reuse, not invention: `driver/can` + `comm/isotp` + `comm/uds` are the programming
stack; the boards layer owns flash geometry/erase/program (a `boards/<b>/flash.c` the
way clocks/pins are owned today); ecu.toml grows a `[boot]` block bound by loom2v like
every module (`docs/com-modules.md` rules).

## Boot decision (REQ-BOOT-001/002/003/010/021)

```
reset → boot manager:
  1. programming request pending?   (magic in a no-init RAM cell, written by the app,
     └─ yes → stay in bootloader        cleared on read — the dtrace-cell pattern)
  2. app header valid && crc ok?
     └─ no  → stay in bootloader    (REQ-BOOT-002: never jump into half an image)
  3. three starts in a row failed, this last one among them?
     └─ yes → stay for a minute     (REQ-BOOT-021: "An application that cannot start", below)
  4. jump to app                    (no wait for a bus or a tester on this path)
```

What the decision costs an ordinary start is step 2, the CRC over the image: 154 ms for an image of 80 KB on the
S32K358, at the 48 MHz its reset leaves, and 50 us for everything else ([s32k358.md](s32k358.md), the boot bench's
item 6). It grows with the image, about 93 cycles a byte.

The app side of (1) is one UDS service the application already speaks: `EcuReset /
programming session` → write the request cell → reset. That is REQ-BOOT-003 with no
new machinery — the request cell is the SRAM4-handshake pattern from the dual-core
work, aimed at a reset instead of a second core.

## The handoff, both directions

**Boot → app: the jump only ever happens from near-reset state.** On the happy path
boot has touched NOTHING before deciding — no PLL, no CAN, no interrupts enabled;
reading a RAM cell and CRC-ing flash needs only reset defaults. So the direct jump is
clean by construction: set VTOR to the app's vector table, load MSP from its word 0,
jump to its reset vector. The app is linked at the app-region base and its startup is
unchanged; any later reset lands back in boot by hardware (boot owns the boot address).

The one state-laden case — after a programming session (CAN up, clocks configured,
a diagnostic session to tear down) — **never jumps**: it writes its result and
self-resets, and the next cycle takes the virgin happy path. Peripheral-state leakage
into the app is eliminated by construction, not managed by a deinit checklist.

**App → boot** is the request cell above (as built: "App → boot, as built" below); **information forward** is its sibling: a
`boot_info` no-init cell, written by boot before the jump: the boot reason — normal, or
programmed on the first start after a download. That start comes one reset after the session, so
the boot manager leaves word of the download in the cell before it resets and its next run turns
it into the reason; any later reset reads normal again (`boards/common/bootcell.h`). No generated
code reads the cell yet: an application can expose it over a DID or a shell command. A third cell counts the starts
that failed ("An application that cannot start", below). All three live in one board-owned
header (the `xcore.h` pattern) and are bound in `[boot]` so generator, app, and boot
manager cannot disagree on the addresses.

### App → boot, as built (P3)

A node declares `[boot]` in its `ecu.toml` (no keys yet: its presence is the declaration), and its
generated diagnostic server (comm/uds, comm/diag, `tools/loom2v/gen_diag.v`) treats `0x10 02` as
the handoff instead of refusing it:

1. **Gated like every service**: by the `[uds] services` table — the 0x10 row, and the handoff's
   own sub-function row `"0x10 02" = { sessions = [...], security = N }` (0x7E outside its
   sessions, 0x33 below its level; absent, the extended session with no level) — then by the
   application's **conditions seam** `boot_handoff_ok()` (REQ-BOOT-015: weak in
   `boards/common/boot_handoff.c`, allowing; an application overrides it in its own glue and
   answers conditionsNotCorrect, 0x22) — and, with `[uds] ready`, on that signal being nonzero
   ([diagnostics.md](diagnostics.md)). A `[doip]` node must put a level on the row (REQ-NET-012).
2. **Answered first**: the positive `50 02` with the P2/P2* record — the bootloader's own
   (`uds.session_answer` is one statement for both servers, pinned by a test) — and
   `reset_req = uds.reset_into_boot` recorded. The application's session does not change: if the
   answer is lost (a refused frame, one that found no room to leave for 1 s, a dropped DoIP
   connection) the handoff is cancelled with the
   server exactly as it was.
3. **Performed as an answered reset** by the comm thread (`diag_target_reset`): the same path 0x11
   takes — the bounded controller drain (REQ-BOOT-012), on a `[doip]` node the
   `doip_tx_pending()` wait, the NvM flush (the 0x27 failed-key state with it) — then the **boot request cell**
   (`boards/common/bootcell.h`, one statement of the cells for both sides, addresses from the
   board's `bootmap.h`) and the reset. `[boot]` also serves DID **0xF195**: the running image's
   header `sw_version`, so a tester can see which image the bootloader started.

**Why the positive answer before the reset, not 0x78 then the bootloader's answer.** ISO 14229-1
allows both for a server that must jump to boot software to enter programming: the application may
send the positive response before the jump, or answer responsePending and leave the final positive
response to the boot software. This stack sends it from the application because:

- **DoIP has no second half**: a network tester's TCP connection dies with the reset, and the
  bootloader's DoIP entity (below) is a new connection that never saw the request, so a 0x78 over
  DoIP is a promise nobody can keep. One rule for both transports beats a per-transport answer.
- **The bootloader would answer a request it never received**: the final response needs the
  request's addressing and suppress bit carried across the reset in the cell — state the boot
  manager does not otherwise need, for an answer the application can give with what it has.
- **The timing in the answer is the bootloader's**: both servers build `50 02` from one function,
  so the P2/P2* the tester adopts are the ones the session it is entering keeps.
- **blobly_net's client takes either** (`blobly/uds` `Client.exchange`: a `0x78` re-arms the wait by
  P2*, a positive answer ends it), so nothing on the tester side decides it.

What the choice costs: after `50 02` the tester must let the bootloader come up before its next
request (clocks and CAN, a few ms after the reset), and a tester that misses that window retries.
The boot manager keeps the promise: the request cell carries WHY it was written
(`BOOTCELL_REQ_HANDOFF`, or `BOOTCELL_REQ_SHELL` for the bench `boot` command), and on a handoff
`boot.Prog.open_handed_off` starts the server in the programming session — locked, and timed by
S3 like any session, so a tester that never speaks loses it and the stay-window (REQ-BOOT-014)
gives the ECU back to the application (docs/diagnostics.md §6, "the session survives the
handoff"). Serving on the ids and bus of the node's own `[isotp]` is the per-node bootloader's,
built per node ("One boot manager, every node", below).

### An application that cannot start (REQ-BOOT-021)

An image can pass its check and still crash or hang at every start: a fault in its first calls, a stored
parameter that it cannot take. Each end restarts the ECU at once ([lifecycle.md](lifecycle.md#a-crash)), so
it would go on for ever, and never answer a tester for long enough to be given another image.

**After three failed starts in a row the boot manager stays.** It answers a tester as in any stay, and the
outputs are as a reset leaves them. After a minute it resets and starts the application again. Where that
start fails too, it stays for another minute, and so on.

| how the run ended | its start |
|---|---|
| a crash, a thread that hung, or the hardware watchdog, on either core, within 10 s | failed |
| the same after 10 s | did not fail: the count begins anew, so an ECU that hangs now and then restarts at once every time |
| a tester's reset, the reset pin, the boot manager's own reset | not counted, and the count stays as it is: the application is started at once |
| loss of power | not counted, and the count is lost |

The 10 s run from the comm thread's first pass, and are longer on a node whose watchdog may need longer to find that
a thread never started (`[lifecycle] transition_ms`, a service's `deadline_ms`).

**What a tester sees while it stays.** F181 reads 2, valid but held back (1 is valid, 0 is no valid image). Another image
begins with no failed start, however it came, and so does a download of the same one. A session of the tester's puts
the next start off for as long as it lasts. Requests in the default session do not, since there may be a tester that
asks for ever; an exchange that is under way is finished first. An ECUReset starts the application at once.

**How it knows.** The boot manager marks the start in a third cell before it jumps, with the checksum of the image it
starts (`BOOTCELL_START_ADDR`, `boards/common/bootcell.h`). The application's comm thread clears the cell once it has run for 10 s (`boot_running`,
`boards/common/boot_handoff.c`). At the next reset the boot manager asks whether a crash record was written since it last
asked (`crash_ended_the_run`, `boards/common/crash.c`), or whether the hardware watchdog was the cause. If so, and the
mark is still there, the start failed. The record stays for the application to report, and a debugger reads it meanwhile.

**What it does not cover:**

- A hang before the watchdog runs, or on a node without one. The watchdog starts last of what the application does
  before its threads ([watchdog.md](watchdog.md)); before that only a crash is found.
- A node with no boot manager: it restarts for ever.
- A boot manager from before this (F180 below `00 03`): it counts nothing.
- An application from before this: a new boot manager does not count the crashes it records. It does count the runs that
  the hardware watchdog ended, and such an application never says that it ran well, so after three of them, days apart
  even, it is held back for a minute. Bring both up to date together, as `make flash` does.

`make sim` in h723_node's directory has the application crash and hang at every start, and passes the minute
([simulated-board.md](simulated-board.md#an-application-that-cannot-start)). h723_node's own board has done it by the clock:
[watchdog.md](watchdog.md#on-the-board).

### One boot manager, every node (as built)

The boot manager is **one program** — `boot/target/main.v` with its C half
`boards/common/boot_glue.c` — built per node by `boot/boot.mk`, which a `[boot]` node's
`gen/loom_build.mk` includes (no Makefile names it). Nothing in it names a board or a node:

| what | from | how |
|---|---|---|
| flash layout, cells | the board's `bootmap.h` (`boards/h755zi`, `h735dk`, `h723`, `s32k358frdm`) | C macros; `scripts/boot_layout.sh` reads the same header for make (the boot's link limit, the app's link at `APP_VECTORS`, the flash addresses) |
| flash driver | the board's `BOARD_FLASH` (board.mk) | `boards/h755zi/flash.c` (dual bank); `boards/common/flash_h72x.c` for the single-bank H723 and H735; `boards/s32k358frdm/flash_c40.c`, which writes the slot only in the boot manager's image and waits out each operation from RAM |
| memory-mapped reads of the slot | `boot_slot_guard` | the boot decision's image check runs between `boot_slot_guard(1)` and `boot_slot_guard(0)`, whose answer 0 makes the verdict "no application". A no-op in `boot_glue.c`; a board whose flash ends the read of a torn word in a fault has its own (`flash_c40.c`), so a cut download cannot keep the boot manager from its programming session |
| bus, ids and their format, flow control, frame format and length | the node's `[isotp]` and its bus | `gen/boot_gen.h` (loom2v): the comm thread's FDCAN index, its `fd`, `rx_id`/`tx_id` (`BOOT_RX_ID`/`BOOT_TX_ID`; normal fixed addressing's derived ids on such a node), whether they are 29-bit (`BOOT_EXT`: `[isotp] ext` or normal fixed addressing — a tester reaches the bootloader on the ids, and in the format, it used for the application), `bs`/`stmin`, `tx_dl` (`BOOT_TX_DL`: the frame length it answers with, above 8 only with `BOOT_CAN_FD`); the link takes the flow control and frame length through `boot.LinkCfg` (`boot/link.v`), every field required, so the image cannot leave one out |
| keys | the node's `[boot]` `image_key` / `session_key` (public, 64 hex; required — no silent default) | `gen/boot_gen.h` |
| 0x29 challenge | the board's TRNG | `diag_board.c`'s `diag_sa_init`/`diag_sa_seed`, the RNG driver the application's 0x27 uses (the board's own file where it has one: board.mk `BOARD_DIAG`) |
| what one image of the two is built with | `BOARD_BOOT_IMAGE`, and the board's `BOARD_BEHIND_BOOT_DEFS` (board.mk; empty on the STM32 boards) | `boot/boot.mk` adds the first to the boot manager's flags, which leaves the MPU off, and the second to the application's |
| how it is flashed | `boot-flash` | st-flash; on a board with a J-Link (`JLINK_DEVICE`), `scripts/jlink.sh flash` with the boot manager's ELF and the factory image wrapped as one |

Its serve loop is not its own either: the transport side — frame intake at the length a frame
arrived, judged against its PCI by the link, a request dropped while an answer is in flight, the answer pumped with a refused frame
aborting it (and its reset), S3 held while an exchange is in flight, the wire drain before a reset —
is `comm/diag/step.v`, the one the application's `Connection` uses; the boot runs it whole
(`diag.serve_step`) and keeps only the decision, the flash ops and the stay-window.

**The FRDM-A-S32K358** runs it: the boot manager starts the application, stays without one or on
a request, returns on tester silence, and erases, programs, checks and marks the slot. It has no
challenge source, so it refuses 0x29 and with it every download a tester asks for; the bench
drives one through the server with the debugger in the tester's place.
[s32k358.md](s32k358.md), "PR 8", has the layout, what its reset entry does for two images, how
the slot is written from the block the boot manager runs in, and the bench.

So a tester addresses the application and then its bootloader **identically**: same bus, same
ids, and on h723_node's CAN-FD canfd_net the same FD frames at the node's TX_DL (64, its `[isotp] tx_dl`;
a tester's frames of any length are taken, docs/can-tp.md §3.5). The boot also
answers DID 0xF195 (the installed image's `sw_version`), the DID the application serves.

`make` on a `[boot]` node builds both images (`all: boot`) with the application linked at the
app slot; `make image SW_VERSION=<n>` wraps it twice (`<node>.img` signed and unmarked for the
field, `<node>-factory.img` pre-marked for SWD); `make flash` is `boot-flash` (the boot at
`BOOT_BASE`, the factory image at `APP_BASE`, a reset). The per-board examples `h755_boot` /
`h735_boot` are gone — they were this program twice, hard-coding `0x7B0/0x7B8`, classic CAN and
the dev keys.

**The H755's CM4.** The boot manager runs on the CM7 and owns only bank 1's app slot. The CM4
satellite (`h755_node_m4`, bank 2 at `0x08100000`) parks until the CM7 application releases it. That
release is **taken once** (`boards/common/xcore_map.h`: `xcore_clk_release` / `_take` /
`_retract`): SRAM4 survives the reset into the boot, so a release left in it would start the CM4's
kernel at once — under a boot that then reconfigures the clocks for programming. The satellite
never takes the same release twice, and the boot retracts it (`boot_park_satellite`) before its
first clock change; the application releases it again once it has set the clocks. A system reset
restarts both cores. Bench check: with the boot in programming mode, `st-flash read` of
`0x38000008` (the release cell) reads 0. A CAN field update does NOT refresh the CM4 image — it is flashed over SWD (`make -C
nodes/h755_node_m4 flash`), as before (non-goal: multi-image orchestration).

**`h723_someip`** (Ethernet only) has no CAN, so no CAN bootloader reaches it: it does not declare
`[boot]` yet. The DoIP binding (below) is what it needs; what is left is a diagnostic server on a
node with no `[isotp]`, and a boot with no bus to open.

### The DoIP binding (as built, REQ-BOOT-019)

A `[boot]` node that also declares `[doip]` gets a bootloader that is its **DoIP entity too** — the
same address, logical address, VIN (DID 0xF190), routing-activation policy, timers and
announcements as the application (loom2v writes them into `gen/boot_gen.h`; `BOOT_DOIP := 1` in
`gen/loom_build.mk` tells `boot/boot.mk` to link the network). A tester reconnects to the
bootloader exactly as it connected to the application.

**The network stack: the application's, not a second one.** Measured on h735_node (H735): the bus-only
boot is 37.3 KB of text; with ThreadX, NetX Duo (ARP/IP/ICMP/UDP/TCP), the ETH driver and the DoIP
seam it is 89.4 KB text + 0.9 KB data — 70% of the 128 KB boot sector (`BOOT_SIZE`, the same on the
H723), and the link refuses an image past it. A bare-metal TCP stack would save ~50 KB the sector
does not need, and be a second network stack (retransmission, windows, ARP) with none of the bench
history of this one — the ARP gleaning of #368 included, which the boot gets by linking the same
`driver/eth/doip_netx.c`. So the boot links the same files the application does:
`driver/eth/netx_up.c`, `doip_netx.c`, the board's `eth.c` and NetX driver, and the loop in
**`driver/doipnet`** (announcements, then one tester at a time, fed to `comm/doip`), which the
application's generated doip thread now calls too.

**Kernel-free decision, kernel on the stay path.** The decision and the jump still run first, from
near-reset state, before anything is initialized (`crt0` only copies `.data` and zeroes `.bss`).
Staying, the boot enters ThreadX (`boards/common/boot_net.c`): the serve loop (`boot/target`,
`serve_d_boot_doip.v`) at the top — a LAN flood must not starve an ISO-TP transfer on the bus — and
NetX's IP thread and the two doip threads below it. The loop rests a tick whenever nothing is in
flight on the bus, woken at once when the doip thread posts a request; on a bus-only node it is
unchanged (`serve_notd_boot_doip.v`, a bare superloop). Each pass serves the bus
(`diag.serve_step`) and the DoIP mailbox through `doipnet.serve_mailbox`, the one the application's
comm thread runs, and a reset waits for TCP as the application's does (`doipnet.drain_tx`). The serve thread has a 16 KB stack: the deepest frames are the Ed25519 verifies
(`bcrypto` verify_start 1.8 KB, finish 1.3 KB, add_pt 1.2 KB per gcc's `-fstack-usage`).

**One server, two transports** (`boot.Prog`): the transport whose request opened the session in
force holds it, and the other is refused conditionsNotCorrect (0x22) until it ends — so the 0x29
unlock earned over one transport is never used over the other (the application's REQ-NET-012 rule,
here by session rather than by unlock, since the boot has one level); a refused request keeps
nothing alive (S3, the stay-window). A request over DoIP is in flight until its answer is
acknowledged, and no reset overtakes it; a reset asked over DoIP whose answer was never acknowledged
dies with the connection, one whose answer was acknowledged never does (a request pipelined behind
it dropping takes nothing with it), and a bus frame the controller refuses cancels neither — one
rule, `uds.RemoteReset` (comm/uds remote.v), which the application's server keeps too; and a connection that drops ends the session
it held once it has spoken in it — a stray connection that drops first does not end a handoff. A
DoIP message holds one ISO-TP message of the node's maximum length (`comm/doip` `msg_len` =
header + addresses + the node's `[isotp] max_message`), so the boot's TransferData blocks fit —
blobly_net's `flash.program` runs over a DoIP connection unchanged (checked against an in-process
entity answering 514-byte blocks).

**The handoff over DoIP.** The application's server accepts a remote 0x10 02 only when its
bootloader serves DoIP (`Connection.handoff_remote`, generated for `[boot]` + `[doip]`; otherwise
0x22 as before), still behind the network tester's own level (REQ-NET-012). It answers `50 02`,
waits for TCP to acknowledge it (bounded 500 ms), and writes the request cell as
`BOOTCELL_REQ_HANDOFF_NET`, so the bootloader opens the programming session **held by the network**.
The tester's connection dies with the reset; it reconnects (blobly_net: `uds.open` on the channel
probes the dead connection and reconnects into the same handle) and goes on with 0x29 — no second
0x10 02. **The time is bounded**: S3 does not run on a session handed off over DoIP until the boot's
DoIP listener is open (`doip_net_ready`, `Prog.net_up`) — no tester can speak before the PHY has
negotiated and the announcements are out, a few seconds — and runs in full from then; a network that
never comes up stops the wait at the node's bound (`BOOT_DOIP_NET_WAIT_MS`: a 5 s link start-up
allowance plus the whole announcement sequence its `[doip]` configures — 15 s at the policy's
maximum), after which S3 and the stay-window give the
ECU back to its application. The cell value is new (`BOOTCELL_REQ_HANDOFF_NET`): a bootloader
older than this binding reads it as a bench request and serves the bus only, so a `[doip]` node's
application and bootloader go on together (`make flash` writes both). `boot/prog_test.v` holds the rules against a reference model of
interleaved bus and network requests, drops and resets; the mailbox's own sequence rules
(`driver/eth/doip_mb.h` — served vs withdrawn, queued, acknowledged on a live socket, dropped) have
theirs in `driver/eth/doip_mb_test.v`.

**Dual-bank caveat for P4:** a full-bank swap swaps the bootloader out with the app —
so bank-swap activation means either boot duplicated at the base of BOTH banks, or
no-swap with per-bank-linked images and a boot-side bank choice. Named now, decided
in P4 with the silicon on the bench.

## Programming session (REQ-BOOT-005/006/009)

Plain UDS, because it is already transport-neutral by construction:

| step | UDS service | notes |
|---|---|---|
| enter | 0x10 programming session | boot manager answers; app forwards + resets (above) |
| identify | 0x22 read DID | bootloader + app version/validity (REQ-BOOT-009): F180, F181 (0 no valid application, 1 valid, 2 valid and held back), F195 |
| authenticate | 0x29 Authentication | challenge/response; the tester signs, the boot verifies with its public key (REQ-BOOT-016) |
| erase | 0x31 routine: erase region | region = app area only (REQ-BOOT-008 enforced here); answered responsePending (0x78), then a sector per step (below) |
| transfer | 0x34 / 0x36 × N / 0x37 | block-wise, per-block ack (ISO-TP flow control does the pacing on CAN; DoIP brings its own). The block follows the connection (below) |
| verify | 0x31 routine: check image | full-image CRC (+ signature when REQ-BOOT-011 lands) — only THEN is the header's valid mark written (REQ-BOOT-005) |
| go | 0x11 ECU reset | boot decision runs again, now finds a valid image |

**Long routines answer responsePending, a sector at a time.** The server announces P2 50 ms, and a
128 KB H7 sector erase takes ~1–2 s with the CPU stalled — on a single-bank part the whole chip,
the network stack included. So the erase routine answers `7F 31 78` and the erase runs a SECTOR
per step (`boot.Prog.step`, `FLASH_SECTOR` from the board's `bootmap.h`): each step starts only once
the previous response has LEFT — on the bus the link idle and the controller drained
(`comm/diag serve_step`), over DoIP acknowledged by the tester (`Prog.work_due`) — erases one sector
and sends the next response (`7F 31 78` while sectors remain, `71 01 FF 00 00` after the last),
pushed over DoIP through the mailbox (`doip_mb_push`, with its own sequence: only THAT push's
acknowledgement lets the next step run, never another request's answer). The gate is one
predicate for both transports (`Prog.work_due`: the routine's OWN preceding response has left).
EVERY response the routine gives — each 0x78 and its final answer (`71 ..` or `7F 31 72`) — is in
flight (`Prog.work_out`) until its transport CONFIRMS it: on the bus a drain that completes
(`wire_drain` returns whether the controller emptied; one that runs out, as in a bus-off, is a
loss like a refused frame, and so is one ISO-TP gives up before it left, N_As), over DoIP the push's own acknowledgement. While it is, the routine
holds S3 and the stay-window, so a late acknowledgement of the final answer cannot leave the
tester answered in a session that has since expired. A lost response is said again before
anything else: a lost 0x78 before any unit runs — after `work_resend_max` lost tries the routine
ends refused (`7F 31 72`), never the work unannounced — and a lost final answer as it was (the
work not done twice), given up after `work_resend_max` tries. A push still waiting when its
connection drops is never sent to the next tester, and the routine goes with it. So no gap
between responses is longer than one sector's erase, well inside P2* (5 s). The image check (0x31
FF01: CRC + SHA-512 + Ed25519 over the image) is answered `7F 31 78` and done in one step the same
way. A 0x36 block is not: at the default its 512 bytes are 16 flash-word programs (H7: 256 bits
each, on the order of 100 µs at most) — a couple of milliseconds of stall at most, inside P2; at a
4095-byte maximum its 4064 bytes are 127 of them, about 13 ms, still inside P2 (50 ms). A request while a routine runs is answered
busyRepeatRequest (0x21).

`comm/uds` today serves DIDs; the bootloader adds 0x10/0x29/0x31/0x34/0x36/0x37/0x11 —
services the host side (blobly_net) already knows how to
drive. The host flasher is a blobly_net `cmd/` tool speaking the same modules.

**Transport neutrality in practice:** the boot manager talks to `uds.Server` through
the same endpoint-binding seam every ComModule uses. ISO-TP/CAN is binding #1; a DoIP
binding is a second transport handing the same byte streams to the same server —
blobly_net already carries a `doip` module for the host half. No service, block
format, or session state may reference frame sizes or bus timing (REQ-BOOT-006);
block size is the transport binding's business, exactly like the trace dump's
`pack_chunk(cap)`.

**The block follows the connection** (REQ-BOOT-020). The bootloader's 0x34 answer advertises the
longest TransferData block its connection's maximum message length — the node's `[isotp]
max_message`, 520 by default — holds in whole flash words: `block_data` = (`max_message` − 2)
rounded down to 32 bytes (`boot.block_data_for`), and maxNumberOfBlockLength is that plus the two
service bytes. A longer 0x36 is refused 0x13; a connection too short for one word per block refuses
0x34 with 0x22 (generation refuses a `max_message` below the 66-byte 0x29 proof anyway):

| `max_message` | data per block | maxNumberOfBlockLength | flash-word programs per block |
|---|---|---|---|
| 520 (default) | 512 | 514 (`74 20 02 02`) | 16 |
| 4095 (system_full's h723_node) | 4064 | 4066 (`74 20 0F E2`) | 127 (about 13 ms at the H7's word time, inside P2) |

The bootloader's message buffers follow it too: the request and response buffers (`max_message`
each, the link reassembling into one and sending from the other), and on a `[doip]` node the
entity's assembly buffer, a receive chunk, the response stream and the mailbox's two buffers — one
block `boards/common/boot_glue.c` declares from `gen/boot_gen.h` (`BOOT_MAX_MESSAGE`, and
`BOOT_BUF_LEN` = the `boot.bufs` layout's total, which the image carves the block by too and parks on
when the block is smaller). Of the boot's 128 KB of RAM:

| `max_message` | bus-only bootloader | on a `[doip]` node |
|---|---|---|
| 520 (default) | 1040 bytes | 3692 bytes |
| 4095 | 8192 bytes | 28720 bytes (about 28 KB: four 4096-byte messages, two DoIP assembly buffers and the response stream) |

Through a DoIP gateway whose maximum is smaller, the gateway lowers the block length the 0x34 answer
offers to its own maximum, and the bootloader takes the shorter blocks as it takes the last one
(REQ-CAN-TP-025, [net.md](net.md)).

## Atomic activation (REQ-BOOT-007) — two strategies, one requirement

The requirement is instance-agnostic; the boards layer picks the strategy the silicon
affords:

- **Dual-bank parts (H755, H743...):** program the inactive bank, verify, then flip
  the bank-swap option bit — activation is one atomic hardware bit; rollback is
  flipping it back. The H755 bench board is the natural first target.
- **Single-bank parts (H735):** erase-then-program in place; "atomic" degrades to
  "valid mark written last" — an interrupted update leaves an invalid header, the boot
  manager keeps the ECU in programming mode (REQ-BOOT-004), and the previous app is
  gone but the ECU is not bricked. Honest, documented downgrade — same rule as the
  generators: fail loudly, never half-work.

## Image container (the contract between build and boot)

`tools/mkimage` wraps a raw application `.bin` into the container the host flasher
transfers and the boot verifies:

```
  offset  field                                         written by
  ┌──────────────────────────── header word 0 (signed) ───────────────────────┐
   0      magic       u32  'BLBT'
   4      hdr_ver     u16  = 1
   8      image_len   u32  bytes of the app image (excludes header + signature)
  12      image_crc   u32  CRC-32 of the image (fast bit-rot pre-check)
  16      sw_version  u32
  20      hdr_size    u32  = 64
  28      word0_crc   u32  CRC-32 over bytes 0..27 (header self-check)
  ├──────────────────────────── header word 1 ────────────────────────────────┤
  32      valid_mark  u32  'VALD'  ← the boot writes this LAST, after verifying
  36..63  reserved (0xFF)
  └────────────────────────────────────────────────────────────────────────────┘
  64                    image  (image_len bytes; --pad-vectors puts vectors @ +0x400)
  64+image_len          signature  Ed25519, 64 bytes  ← --sign; over header[0..32] ‖ image
```

Two words by design: the **valid mark lives alone in word 1** so it can be programmed
last (a torn update leaves an *invalid* header — unbrickable, REQ-BOOT-005). The
**signature covers header word 0 ‖ image** — so `image_len`, `image_crc`, and
`sw_version` are all bound and cannot be tampered — and is excluded from what it
signs (the valid mark is the boot's to write). `[boot]` in ecu.toml binds the
request-cell address, app region, and DIDs so generator, app, and boot agree on the
layout — one config, as always.

Build invocations:

```sh
make tool-mkimage   # the tool, built once (tools/tools.mk)

# field image — the boot verifies the signature and marks it valid itself
bin/.tool-mkimage app.bin app.img <ver> --pad-vectors --sign examples/keys/mkimage.seed

# factory image — pre-marked, SWD-only, physical-trust path (no --sign; the two
# are mutually exclusive: pre-marking would bypass the signature check)
bin/.tool-mkimage app.bin app.img <ver> --pad-vectors --valid
```

## Trust model — what the tester holds vs what the ECU holds

Asymmetric all the way down (P5): the **private key never touches an ECU or a build
machine** — a signing service / HSM owns it. Every device only holds the **public**
key and can *verify* but never *forge*. The boot manager is the **root of trust**:
it's the small immutable stage that holds the key and gates both the image and the
session.

```mermaid
flowchart LR
    subgraph SIGN["Signing service (offline / HSM)"]
        PRIV["Ed25519 PRIVATE key<br/>(never leaves)"]
    end
    subgraph TESTER["Tester (blobly_net cmd/flash + GUI)"]
        IMG["signed image.img<br/>= header ‖ image ‖ sig"]
        TPRIV["tester PRIVATE key<br/>(for 0x29 session auth)"]
    end
    subgraph ECU["ECU — boot manager (immutable, root of trust)"]
        PUB["Ed25519 PUBLIC key (baked in)"]
        VER["verify: signature + 0x29 challenge"]
        FLASH["app slot (bank / sectors)"]
    end
    PRIV -->|signs image at release| IMG
    IMG -->|UDS transfer over CAN/DoIP| VER
    TPRIV -->|signs the ECU's challenge| VER
    PUB --> VER
    VER -->|only if BOTH verify| FLASH
```

Two independent gates, both anchored in that one public key:

- **Session gate (0x29)** — before any erase/download, the tester proves it holds a
  private key by signing an ECU-chosen random challenge (below). Stops an
  *unauthorised* tester from starting a reflash.
- **Image gate (signature)** — the boot verifies the image signature before writing
  the valid mark, and (as `check_and_mark`) rejects an unsigned or wrongly-signed
  image. Stops a *tampered or forged* image from ever booting, even if the session
  gate were somehow bypassed. This is the last line of defence.

> Key separation: this stack uses **two** dev keys, named for their consumer
> (`examples/keys`): `mkimage.seed` (the **release** key — signs images, verified by the
> boot's `image_key`) and `tester.seed` (the **tester** key — authorises 0x29 sessions,
> verified by the boot's `session_key`). Different custody, different blast radius: leak
> the tester key and someone can *start sessions*; leak the release key and someone can
> *forge firmware*. Production keeps the release seed in a signing service/HSM and the
> tester seed with the technician (ideally per-technician PKI, not a shared file).

## Session authentication — UDS 0x29 (REQ-BOOT-016)

The boot's flash-write services (erase/download/transfer) are locked until the tester
authenticates. `0x29` replaces the legacy `0x27` seed/key: instead of a shared secret,
the ECU issues a random challenge and the tester returns a **signature** over it, which
the ECU verifies with the public key it already holds. Nothing extractable from an ECU
lets an attacker forge it.

The bootloader's profile is its own: sub-functions 01 (challenge) and 02 (proof). An
APPLICATION can serve 0x29 too, with `[uds] access = "authentication"` — ISO's 05 / 06
(requestChallengeForAuthentication, verifyProofOfOwnershipUnidirectional) granting a security
level instead of the flash services ([diagnostics.md](diagnostics.md) §3.1). Both are Ed25519,
verified by the same `bcrypto` verifier, with one dev key — `examples/keys/tester.seed` signs for
both, its public half the bootloader's `session_key` and an application's `auth_keys = { "1" =
"reference" }` — but not one message: the bootloader's proof signs the bare 32-byte challenge, an
application's a domain-separated message (a context, the level, the challenge), so a proof made
for one is never a proof for the other.

```mermaid
sequenceDiagram
    participant T as Tester
    participant B as Boot manager (ECU)
    Note over B: flash services LOCKED (NRC 0x33)
    T->>B: 0x10 02  (enter programming session)
    B-->>T: 0x50 02
    T->>B: 0x29 01  requestChallenge
    B->>B: draw random nonce (challenge)
    B-->>T: 0x69 01  challenge
    T->>T: sign(challenge) with the PRIVATE key
    T->>B: 0x29 02  proofOfOwnership = signature
    B->>B: Ed25519 verify(pubkey, challenge, signature)
    alt signature valid
        B-->>T: 0x69 02  authenticated
        Note over B: flash services UNLOCKED
        T->>B: 0x31 FF00 erase → 0x34 → 0x36×N → 0x37
        T->>B: 0x31 FF01 check image
        B->>B: CRC + Ed25519 verify(image) before the mark
        B-->>T: marked valid → 0x11 reset → app runs
    else invalid / silent tester
        B-->>T: 0x7F 29 (or S3 timeout → re-lock, REQ-BOOT-013)
    end
```

Note the two verifications are distinct: 0x29 authenticates the **tester** (a live
challenge, so a captured session can't be replayed), and `check image` authenticates
the **image** (a signature over the bytes). Both must pass.

## Threat model — what P5 covers, and what it does not (yet)

Being precise so "signatures verified" is not mistaken for "fully locked down."

**P5 guarantees** — rooted in a public key the ECU holds:

- **Image authenticity/integrity.** A forged, tampered, or unsigned image cannot
  boot: the boot verifies the Ed25519 signature before writing the valid mark.
- **Session authorisation.** An unauthorised tester cannot start a reflash: the
  0x29 challenge/response admits only a private-key holder, and the live
  challenge defeats replay.

**Not covered yet** — each is a *layer on top*, not a flaw in the crypto:

1. **Replacing the root of trust itself.** The boot manager and its baked key are
   immutable only *by convention* — the app-update path cannot write the boot
   region (REQ-BOOT-008), but SWD/JTAG still can. An attacker with debug access
   could reflash the boot and swap the public key. Closing this needs the
   silicon's own mechanisms — **RDP level 2** (disables the debug port,
   irreversible), **write-protecting the boot sector**, and, where the part
   provides it, **secure-boot option bytes** that make the ROM verify the boot
   manager at power-on. That completes the chain (silicon → boot → app); today we
   built only the boot → app link. **REQ-BOOT-018**; a hardware-config phase (P6),
   validated on a *sacrificial* board because RDP2 cannot be undone.
2. **Private-key custody.** In dev the signing seed is a file (`examples/keys`).
   Production keeps it in an HSM / KMS on the signing side; the ECU is agnostic
   (it verifies with a public key) — swap the signer, the boot test is unchanged.
   The `$BLOBLY_FLASH_SEED` seam is where that swap happens.
3. **Rollback.** A validly-signed *old* image (with a since-fixed vulnerability)
   still verifies. `sw_version` is in the header but nothing enforces
   monotonicity; anti-rollback (a stored minimum version) is a future rung.
4. **Confidentiality.** Images are signed, not encrypted — the firmware is
   readable on the wire and in flash. If IP protection matters, add image
   encryption (a separate concern from authenticity).

### Trust anchor: a raw key today, certificates later

The boot holds **one raw Ed25519 public key**, baked in — the simplest trust
anchor ("trust exactly this key"), the same model as an SSH `authorized_keys`
entry or verified-boot with an embedded key, and common in embedded secure boot.

The mainstream automotive answer is **X.509 certificates**, and *real* UDS 0x29
uses them: its `verifyCertificateUnidirectional`/`Bidirectional` sub-functions
transmit a certificate the ECU validates against a stored **root CA** before the
challenge/response. This stack implements a **simplified 0x29 profile** that skips
the certificate and uses the raw key directly. What a certificate chain would buy,
and why it is deferred:

- **Rotation / revocation** without reflashing every boot: rotate a leaf/
  intermediate; the ECU trusts anything the CA vouches for. A single baked raw key
  means a compromised key ⇒ reflash all boots.
- **Delegation** to multiple *limited* signers — per-plant, per-supplier, or a
  per-technician key for 0x29 — all trusted via one root the ECU stores.
- **Identity + metadata** — validity periods, key-usage constraints the ECU checks.

The cost is why it is not here first: **ASN.1/DER parsing is heavy and a real
attack surface** (cert-parser bugs are a CVE genre), and a full chain drags in
more crypto. A minimal cert format, or rotation via a signed *key-list*, is a
lighter middle ground if the trade pinches before a full PKI earns its way in.

## Phasing (each rung bench-verified, as usual)

1. **P1 — boot manager skeleton** on the H755: header check + jump + request cell;
   no comms yet. Proves the layout and the decision logic.
2. **P2 — CAN programming session**: ISO-TP + UDS erase/transfer/verify on the bench;
   host flasher tool in blobly_net. First real reflash over the wire.
3. **P3 — app-side handoff**: programming session request from the running
   application (NM-aware: hold the bus awake during the session). *The app side is
   generated (`[boot]`, "App → boot, as built"); the bench run comes with the
   per-node bootloader.*
4. **P4 — atomic activation** (REQ-BOOT-007, instance-agnostic): the requirement is
   "run the whole old or the whole new image, never a mixture." *Implementation note*
   — the boards layer picks the strategy the silicon affords: dual-bank swap on
   parts that have it (H755/H743), the valid-mark-last degrade on single-bank parts
   (H735). The requirement names neither; see "Atomic activation" above.
5. **P5 — authenticity** (REQ-BOOT-011/016): asymmetric (Ed25519 + SHA-512, the
   no-alloc `bcrypto/` module, RFC-vector verified). **Both rungs done and
   bench-verified** — image signing (verify before the mark) *and* the 0x29
   session gate (challenge/response, TRNG-backed), with the release and tester
   keys separated (see the trust model + sequence above). Key management (the
   private keys off every ECU) is a deployment concern the design names but does
   not own.
6. **P6 — hardware root of trust** (REQ-BOOT-018): RDP2 + boot-sector write
   protection + secure-boot option bytes, so the verifier itself can't be swapped.
   Irreversible — validated on a sacrificial board. Optional siblings: a
   certificate chain (rotation/revocation/delegation), anti-rollback, image
   encryption — each earns its way in against the threat model above.
7. **Ethernet/DoIP binding** — *built* (REQ-BOOT-019, "The DoIP binding" above): a new binding,
   not a redesign — the same `Prog`, the application's network seam.

## Non-goals (now)

- Bootloader self-update (field-updating the updater — needs the dual-image dance
  applied to boot itself; revisit when a real deployment demands it).
- Delta/compressed updates, multi-image orchestration across cores (the satellite
  image rides the owner's flash banks for now).
- Production key management (P5 notes the seam; a deployment owns the keys).

## Entering programming mode — production practice vs this stack

Production bootloaders wrap the entry and the session in layers this stack
implements partially (by design — each deferred layer has a named seam). The
map, so nobody mistakes the bench workflow for the field workflow:

**1. Pre-conditions (before entry).** An OEM application refuses the switch to
programming mode unless the vehicle state allows it — speed = 0, engine off,
battery voltage in a safe window, transmission in park — answering NRC 0x22
(conditionsNotCorrect) otherwise. The gate belongs to the application layer
(only the app knows its state model; the boot manager cannot know vehicle
state and never will): `[uds] ready` names the signal its FB writes, or
`boot_handoff_ok()` answers in C (REQ-BOOT-015, "The handoff, both directions" above).
system_full's nodes refuse while the car is in use
([vehicle-power.md](vehicle-power.md), SYS-REQ-PWR-026). Nothing here measures
the supply; an application that does folds it into the same signal.

**2. Entry strategy.** The two production shapes are unlock-the-app-first
(0x27 to the application, then 0x10 02 triggers the reset) and
authenticate-in-boot (free transition, locked bootloader). This stack is the
second shape: the app's entry path carries no authentication, and every
write/erase service in the boot refuses (NRC 0x33) until the in-boot
SecurityAccess handshake passes. A production deployment layering UDS into
the application would likely move to the first shape — the bootcell transition
flag is already the mechanism both shapes share.

**3. Session discipline (ISO 14229 timers).** The programming session dies
after 5 s of tester silence (S3server, REQ-BOOT-013): back to the default
session, security re-locked, a half-done download abandoned. And a boot
entered BY REQUEST over a valid app returns to the application after a
bounded quiet window (REQ-BOOT-014) — a dead tester must not park the ECU in
boot until power-off. TesterPresent (0x3E) keeps a session alive through
longer tester-side pauses.

**4. Authentication (0x27 today, 0x29 at P5).** The seed/key here is a
placeholder pair sharing one function with the host (`expected_key` — the P5
replacement point). Production practice: a DEDICATED security level for
flashing (distinct from any application diagnostics level), and increasingly
UDS 0x29 Authentication — a PKI challenge/response (the tester signs the
ECU's random challenge; the boot verifies against an OEM public key in
protected storage) per ISO/SAE 21434 expectations. P5 (REQ-BOOT-011) covers
both rungs: real seed/key material first, 0x29 + signed images when a
deployment demands them.

**5. The last line: image verification before the mark.** Independent of any
session security, the check routine (0x31 FF01) hashes the flashed image and
only THEN writes the valid mark — today a CRC-32 (integrity), at P5 a
cryptographic signature (authenticity), same choreography. A tester that
somehow bypassed every session barrier still cannot make the boot manager run
an image that fails this check; a torn or tampered transfer leaves an invalid
header the decide() path refuses forever.

## Bench log — P5 authenticity, 2026-07-16 (H755)

The full asymmetric chain on real silicon:

- **Ed25519 image signature** verified on the CM7 before the mark: a
  `mkimage --sign` image (51 KB, dev key) delivered over CAN → the boot streamed
  the image through SHA-512 + Ed25519 verify (no-alloc, no heap on the target) →
  valid mark → reset → app v10 ran. A wrongly-signed or tampered image is
  refused (no mark).
- **0x29 session gate** with the STM32H7 **hardware TRNG** as the challenge
  source: request challenge → tester signs with the dev private key → CM7
  verifies with the baked public key → flash services unlocked. A **wrong tester
  seed** is rejected with NRC 0x35 and nothing is flashed.
- The boot image is 38.6 KB (crypto included), verify path allocation-free
  (`lint_vinit` + the no-heap source guard), challenge from `board_rng` (HSI48
  kernel clock, bounded polling → conditionsNotCorrect if the RNG is dead).

Dev keys: `examples/keys/mkimage.seed` (release, verified by `image_key`) +
`tester.seed` (0x29, verified by `session_key`) — both public halves baked into the
boot. `cmd/flash` takes the tester seed from
`$BLOBLY_FLASH_SEED` or the dev default.

## Bench log — NUCLEO-H755ZI-Q, 2026-07-15 (first silicon pass)

The dry-coded chain, end to end on the H755 bench (ST-LINK + PCAN, classic 500 k):

- **P1 jump**: boot at sector 0, `mkimage --valid --pad-vectors` app at APP_BASE —
  header magic + CRC over 50 KB verified, VTOR/MSP/jump; the full ThreadX app
  (both cores, NM, telemetry, NvM persist) runs linked at `APP_VECTORS`. The app
  side is one make flag: `make APP_LINK=boot` (defsym-driven FLASH origin).
- **app→boot rung**: the `boot` shell command writes the SRAM4 request cell and
  resets; the response is deliberately lost to the reset (0x11-style — silence is
  the ack). Boot takes the request and stays.
- **P2 CAN reflash**: session → seed/key → UDS erase (0x31 FF00, real 128 KB
  sector) → 50 956 bytes in 100 ISO-TP blocks → on-target full-image CRC (0x31
  FF01) → valid mark written → reset → the delivered app runs.
- **Pull-power mid-transfer**: flasher killed ~30 blocks in, board reset — the
  torn image (header landed, tail missing, no valid mark) is REFUSED, boot stays,
  bus silent; recovery = plain reflash from programming mode → app runs.
- **Bootcell**: NVIC-reset survival (request honored) and POR/stale-garbage
  rejection (fresh flashes jump straight to the app) both observed.

Dry-code gaps the bench found (all fixed in this pass):
1. Boot never muxed PD0/PD1 (`board_can_clock_pins_init` — `blob_can_open` does
   clocks, not pins): programming session timed out into a dead wire.
2. `Prog.seed`'s struct-field default ('BLOB') is `_vinit` work that freestanding
   never runs — the __global read seed 0, the tester took the already-unlocked
   convention and skipped the key, every guarded service NRC'd 0x33. Third
   sighting of the vlang `_vinit` trap; seed is now assigned explicitly.
3. Host side: SocketCAN's default `txqueuelen 10` drops the ISO-TP burst
   (`No buffer space available`) — `ip link set can0 txqueuelen 1000`.

Known polish (not blocking): the 0x11 positive response is lost to the immediate
reset (drain the Tx FIFO first); `st-flash erase` mass-erases — never use it for
a single sector on a populated part.
