# blobly_emb — project guide for coding agents

> **This is the guide.** `AGENTS.md` is a pointer FILE here, real rather than a
> symlink: two agents look for two names — Claude Code reads `CLAUDE.md` and nothing else, Codex
> and others read `AGENTS.md` — and a symlink either way round becomes a 9-byte text file on a
> checkout without symlink support, so whichever tool follows the link silently gets a one-word
> guide. That failure is not hypothetical: this repo had no `CLAUDE.md` at all, so a whole
> Claude session worked here without ever reading these rules.

Embedded automotive stack in V: sim-first, multicore (AMP), **no runtime heap**.
A lean alternative to AUTOSAR Classic — app components with typed ports + periodic
handlers, wired by the **Loom**, over a comms stack we own. **Start with
`docs/architecture.md`** for how the pieces fit. See `docs/` for the deeper
rationale (`no-alloc.md`, `memory-protection.md`, `multicore-perf.md`,
`threadx-amp.md`, `service-threads.md` — application threads paced by data, and the buffer pools between them — `fb-placement.md` — what an FB can do on each core, as REQ-PLACE-* —
`communication.md`, `can-tp.md` — ISO-TP on CAN: what of ISO 15765-2 is implemented and the choices the standard leaves open — `diagnostics.md` — the fault-memory / diagnostic-server
plan (#286–#288) — `autosar-comparison.md` — which RTE/COM
patterns we keep, plan, or skip — `ways-of-working.md` — how many teams + a
weekly DBC stay in sync via the signal-name contract — `porting.md` — the
board layer and the CAN/OSAL backend seam for a new target — `testing.md` — what is tested
where, and why — and `s32k358.md` — the
FRDM-A-S32K358, its J-Link and its bench results).

## Layout

```
examples/<name>/   a FREESTANDING app (own Makefile, `make all`):
   ecu.toml bus.dbc   configuration
   app/ (module app)   Function Blocks       hand-written (app) — ONE per node, in the owner's
                       folder: a satellite image resolves it there (REQ-INV-007, fb-placement.md)
   main.v (module main) entry: open CAN + gen.run  platform (hand, tiny)
   sig/ (module sig)   signal types          ┐ GENERATED (from [[signal]].fields)
   ports/ (module ports) In/Out structs      │
   gen/ (module gen)   codec/tables/glue +   │  (incl. the COM bus bridge:
                       COM bus bridge + run() ┘   bus endpoints -> rx/tx codec)
loom/   the Loom: scheduler (the de-AUTOSAR'd "RTE"), and app_call, the one way from generated code into an
        FB's handler: the FBs' state and ports are the thread's application memory `g_appmem_<thread>`
        (tools/loom2v/gen_app.v), placed by the generated gen/app_mem.ld that every board linker script
        includes — an image with no FB links with `-L$(REPO)/boards/common/no_app` in place of `-Lgen`
        (docs/memory-protection.md "Application memory"). On a ThreadX board app_call runs the handler
        without privileges, on a stack in that memory (`stack` of a `[[partition.thread]]`, or of a `[[service]]`):
        boards/common/app_call.c, whose system call is the way back, and a service's way to its pool ends
        (`app_sys`); `app_call_trusted` is a plain call, for a partition with `trusted = true` (gen_app.v
        `app_trusted`: bare metal and the H755's CM4 must say it; no other node does)
comm/   comms stack: com (tx modes; encode_raw, the ONE send encode — in every
        `_set` of the DBC codec, emitted by tools/candb encode_lines, saturated to the DBC range and
        counted, a `tx_saturations` DID reads it (#306); the host bridge and the ThreadX comm thread
        send through ONE template, a function per frame, emitted by tools/loom2v/gen_tx.v: any DBC
        layout, every tx mode, E2E and SecOC, only where a signal's latest value is read from differs; every sent frame starts at its initial payload — each
        signal at GenSigStartValue or the in-range value nearest 0, candb init_payload, emitted by loom2v
        pdu_init_lines alone (#399); the receive rule — RxMonitor / RxGate in rxmon.v, ONE rule the host
        bridge and the ThreadX comm thread both run, emitted by tools/loom2v/gen_rx.v), e2e (AUTOSAR E2E
        Profiles 1 and 5 — P05 on CAN frames only, chosen per frame by `[[frame]].e2e.profile` or the DBC's
        `E2EProfile`; `tools/loom2v` FrameCfg.e2e_call the ONE spelling of a CAN frame's protect/check call; the SOME/IP trailer is P01 only and spelled in gen_event.v), someip (the header, `check_event`, and
        `Walk`: the several messages one datagram may carry, taken by the host bridge and the ThreadX eth thread
        through the same generated lines, tools/loom2v/gen_event.v — the ONE emitter of an event's packing, sending and receiving, for the PC and the boards; an event carries up to `max_event`, 1,400 bytes, its signals arrays too (`"[50]f32"`), 64 with E2E, or in place of signals the blocks of a `[[bulk]]` pool with the eth bus at one end and a service at the other (`pool = "<name>"`, gen_pool_event.v, tools/ecumodel/pool_event.v); an event goes to one peer or, with
        `[[frame]] group`, to a multicast group its receivers join, system_full's PowerStatusEvent; against vsomeip by hand,
        `make deps-vsomeip` then `make -C examples/host_someip interop`, docs/someip.md "Interop"), secoc (AES-CMAC), isotp (15765-2: a link holds no buffer — its owner binds them, sized by the node's `[isotp] max_message`, 8..4095, default 520; it transmits at the node's `[isotp] tx_dl` — 8, or a CAN-FD length up to 64 on an fd bus — and receives any frame length; N_As / N_Bs / N_Cr / N_Ar; ids by normal addressing, 11-bit or 29-bit with `ext`, or normal fixed addressing — `sa` / `ta`, `addressing.v` `fixed_id` — read by ONE reader, `tools/ecumodel` `diag_ids`, for `[isotp]` and a system node's `diag` alike — a dissolved node's `[isotp]` that states no physical ids takes its `diag`, which sysgen lowers into it (a `functional_id`, and an `ext` agreeing with the allocation, may be stated beside a normal-addressing one), and one that states them must equal it (REQ-TOPO-014); a `diag` with one of `req` / `rsp` is refused; the format is part of the id everywhere; run on silicon once (zone_a, `isotp-29bit-silicon`); no extended or mixed addressing, no hardware acceptance filters; docs/can-tp.md), uds (14229 — it
        serves 0x31 `[[routine]]`s, each run by an FB through two cells, and answers responsePending
        0x78 while one runs: routine.v, pending.v; 0x2F on a live `[[did]]` with a `control`, the
        tester's value replacing the FB's where the owner encodes the signal: io_control.v; a `[[did]]`
        with `can_errors = "<bus>"` answers what the CAN driver counted on that bus, the receive overruns
        and the bus-off recoveries: can_errors.v, tools/loom2v/gen_canerr.v; a node
        unlocks its levels by 0x27 or — `[uds] access = "authentication"` — by 0x29 ACR with Ed25519, auth.v, the same levels, count and lockout, every unlock granted or dropped through `Server.relock` / `end_levels` alike — a proof answered 0x78 and verified a slice per pass while its answer is owed (pending.v), never a whole verify in one pass; docs/diagnostics.md §3.1), udsauth (the per-level 0x29 public keys and bcrypto's stepped verify, `VerifyJob`, behind `uds.AuthOps`; `scripts/auth_target_check.sh` cross-builds such a ThreadX node), nm,
        fault (debounce + fault memory behind 0x19/0x14/0x85; snapshots, extended data, displacement
        and its persistence in the NvM journal — entry.v, persist.v; start.v, a test done once a start:
        the crash fault), param (variant coding: read-only
        FB inputs coded with 0x2E on a bound DID, one NvM journal record each, docs/diagnostics.md §3.4),
        evq (boards/common/evq.h's API for generated code: the ring under a queued `[[signal]]`,
        `queue = N`, its storage one platform-owned arena that generated code holds offsets into, whose events run a handler with `on = "<Signal>"` once each — rules in
        tools/ecumodel/queue.v, emission in tools/loom2v/gen_queue.v, and gen_xqueue.v for one between two cores' images (boards/common/xevq.h: the ring in the sender's window, the reader's end in its own), REQ-EVQ; docs/communication.md
        "Queued signals"; examples/service. A queue also wakes a `[[service]]`: application code on a
        thread of its own, for work longer than a period — rules in tools/ecumodel/service.v, which
        lowers it to an fb-shaped unit (`app_units`), emission in tools/loom2v/gen_service.v, the wait
        in boards/common/service.c and osal_native.c, REQ-SVC; docs/service-threads.md;
        examples/service),
        bulk (bulk.h's pool API for generated code — its own module because V3 stops declaring a
        module's `fn C.` functions once a file in it includes a C header — and handles.v, `Tx` / `Rx`: what
        a service holds of a `[[bulk]]` pool as `io.<pool>`, on_wake's third argument, typed by its side: the
        number of an end, each call one call to the platform (`bulk_serve`, on a board through app_call.c's
        system call), which answers the thread that opened the end and copies with the service's rights;
        ends.v, `TxEnd` / `RxEnd`, are the ends themselves, in the thread's `g_st_`, which the Ethernet thread
        calls directly; no address leaves one, one copy at each end. A `[[bulk]]` end that names a service's thread
        is that service's (`bulk_service_ends`), one that names a partition is platform code's; emission
        in tools/loom2v/gen_bulk.v, a moved buffer wakes the service at the other end in the same image;
        its storage one platform-owned arena in store_*.v, generated code holds a pool's offset (`bulk_offsets`),
        a cross-core pool's the shared window;
        REQ-SVC-006/007; examples/service), diag (the UDS server on its ISO-TP
        connection and the order a pass runs it — the host bridge calls it; the ThreadX comm
        thread from R2; its transport step — intake, busy guard, pump/abort, S3 hold, wire
        drain — is step.v, which the bootloader runs whole as serve_step), diagroute (a DoIP
        gateway's tester on its buses: a diagnostic message for a node behind it forwarded on the
        node's ids and its answers returned from its logical address — REQ-NET-019, only for a
        tester holding the gateway's own unlock for its connection, REQ-NET-020; up to the
        gateway's own max_message — a longer answer answered 0x14 in the node's name, a routed 0x34's
        block length lowered to it, REQ-CAN-TP-025 — and a request up to its node's ([[doip.route]]
        max_message; longer is NACK 0x04), REQ-CAN-TP-023, sent at its node's frame length ([[doip.route]]
        tx_dl, REQ-CAN-TP-026); docs/net.md)
driver/ driver port: can — SocketCAN (host) / FDCAN at register level (the boards') / ST FDCAN HAL /
        AUTOSAR CanIf (CDD); see docs/porting.md. tools/canregs runs the two register-level ones, can_fdcan.c and
        can_flexcan.c, on the host against a model of their controllers: full queues, lost frames, bus-off
osal/   OS abstraction: time, cores, IOC (sim=POSIX, target=ThreadX AMP); txport_linux/ is our ThreadX
        port for Linux: a core is a process, its threads share one Linux thread, an interrupt is a
        signal (its README.md; after a change run scripts/threadx_linux_test.sh, with -m32 and with TXDEFS=-DTX_LINUX_SWAPCONTEXT;
        ASAN=1 on tools/threadx_amp, examples/linux_two_core, examples/linux_eth and `make linux` of domain and telem builds with AddressSanitizer)
boards/ a target board: board.mk (MCU flags, device headers, BSP sources, linker scripts), its startup
        and clocks. A fifth, sim_m7, is QEMU: zone_a's image run on the PC by `make sim` in its
        directory, its generated C first compared with the board's, then crashed, hung and kept from starting on purpose
        (sim_crash_test.py, with misdeeds.c in a handler's place for what application code may not do;
        `scripts/app_threads_check.sh` runs two threads of handlers and two services there) (docs/simulated-board.md; needs qemu-system-arm; CI's cross job runs it). A
        sixth, linux, is the PC itself with real
        cores: each a pinned process on osal/txport_linux, started by chip.c; its nodes are
        examples/linux_two_core with linux_two_core_sat, and examples/linux_eth, whose NetX runs over a TAP
        interface behind the boards' own NetX driver (eth.c; `make tap`), each checked by `make test` there
        (32-bit: needs gcc-multilib; docs/threadx-linux-port.md). `make linux` in system_full's domain builds both of that H755
        node's images for it from the board's own generated C and runs domain's bench suites on them, unchanged,
        with blobly_net (bench.py: on a CAN interface, or bridged to blobly_net's UDP software bus where the kernel
        has no CAN), then nodes/domain/test/test_blocks.py, which looks into both cores' memory (needs gdb); in
        telem it does the same on Ethernet, in a network namespace: the bench's Lua suite and pytest
        ones, nodes/telem/test). A board with no boot manager says `BOARD_BOOT := none`, one with its own way into application
        code `BOARD_APP_CALL` (docs/porting.md). Four boards: h723, h735dk, h755zi (STM32H7, ST-LINK) and s32k358frdm (NXP
        S32K358: ThreadX on both cores; CM7_0 starts CM7_2, whose images link the same board.c with
        -DBOARD_SATELLITE; the NvM journal in the C40 data flash behind flash_c40.c, which
        refuses every address but data-flash sectors 1..15 and, in the boot manager's image, the
        application slot (written from RAM), host-tested by tools/c40 in both builds; J-Link
        through scripts/jlink.sh: docs/s32k358.md); common/ holds
        what they share (startup.c, the ThreadX glue, board.h, and crash.c: every processor fault, V
        panic and interrupt nobody handles, in every image, is recorded at the board's `CRASH_ADDR` and
        resets the chip through `diag_sys_reset`, sys_reset.c; a debugger stops first. A board names both
        files in `BOARD_CRASH`; the Linux board, whose faults are signals, a third, crash_signal.c; watch.c, the
        watchdog (`[watchdog]`, on by default in every image with a kernel; docs/watchdog.md, REQ-WDG): each thread
        counts its passes in its own word of `g_watch` (tools/loom2v/gen_watch.v; limits in tools/ecumodel/watch.v,
        `deadline_ms` of a `[[partition.thread]]` or `[[service]]`), the kernel tick judges them all and feeds the hardware
        watchdog, the board's `BOARD_WATCHDOG` file, only while none is late, and a late thread is recorded as a
        crash is and resets the chip; a generated second core's image judges its own threads the same way, and
        watchdog_sat.c stands in for the hardware there: a word in its half of the shared window (`xcore_alive`,
        xcore_map.h), which the owner's tick watches (`watch_core`; a hand-written image says `watched`); tools/watch runs the judge on the PC, and
        sysnode, telem and h755_io_analog say `enabled = false` until the bench has run them with it — a thread added to generated
        code needs its `watch_pass` line, and a driver that stops the core for long its `watch_hold_ms`; and mpu.c: the MPU on in every image but a bootloader's and the Linux board's, whose page tables do it, with the board's
        `mpu_map.h` (held against its linker scripts by tools/mpumap, and with it the S32K358's `xrdc_map.h`: what the chip
        itself allows each core and DMA, which xrdc.c there turns on before CM7_2 starts, unless the node says
        `[target] core_protection = false`, as the one example does: on the board it does not hold CM7_2 yet, whose
        accesses are secure ones (docs/s32k358.md); tools/xrdc runs
        its CM7_0 half on the PC) and `MCU_MPU_REGIONS`: no write to
        code, no execution from RAM, nothing at address 0, and a 128-byte guard under the main stack and
        the running thread's, which tx_switch.c moves at every switch — so a thread's stack is declared
        256 bytes larger than it needs, `stack_global` in tools/loom2v and `MPU_GUARD_ROOM` in C — and the
        next thread's application memory with it; tx_user.h, the kernel's configuration in every image,
        turns that hook on and keeps a word for it in each thread. docs/memory-protection.md.
        `-DTRACE_SWITCHES` is what makes an image record its thread switches)
ecu/    the ECU lifecycle: modes (`decide`, the one rule), init order, and across cores the ECU
        manager's `Coordinator`, each core's `Participant` and the link between them (link.v:
        lanes, MemLink) — on the H755 its cells are in SRAM4 (docs/xcore.md "The lifecycle");
        start, sleep and reset end to end, built and planned: docs/lifecycle.md, and "A crash" there:
        crash.v lays out the record for a tester, the node reports it by `[[fault]] on = "crash"` and
        `[[did]] crash = true` (tools/loom2v/gen_crash.v); what wakes the
        whole car and when it sleeps (a draft): docs/vehicle-power.md, whose power-mode machine
        is ecu/power
tools/  BUILD-TIME only (heap OK): dbc2cfg, cfg2v, loom2v, sigmap, benches, candb
cmd/    backend harness (threadx_demo)
```
The framework (loom/comm/driver/osal) is shared; each example owns its config,
FBs, and generated code. Imports are short (`import sig`/`ports`/`osal`) via V's
`-path`. No generated file lives in a hand-written dir; app never mixes with
platform.

**Configuration schema** (`tools/cfgschema`): ONE table per file — every table and key of
`ecu.toml` and `system.toml` with its type, required flag, default, enumeration or range and a
one-line description, as data. `ecucheck` walks an ecu.toml against it (unknown keys, types,
required keys); sysmodel takes each system.toml table's key set from it; the leaf checks (a range,
an enumeration — in ecumodel, loom2v and sysmodel) read their bounds with `cfgschema.ecu.key(ctx,
name)` / `cfgschema.system.key(...)`, so a limit is stated once; the relation checks (cross-key,
cross-node) stay where they are. A bound the runtime owns (DoIP timers, UDS levels, fault-memory
sizes) is read from the runtime module there, not copied. **[`docs/config-reference.md`](docs/config-reference.md)**
and `schema/{ecu,system}.schema.json` are GENERATED from it (`make config-docs`, `tools/cfgdoc`);
`make check` fails when they are stale. `.taplo.toml` maps `**/ecu.toml`, `**/gen-*.toml` (sysgen's
complete ecu.toml) and `**/system.toml` to the schemas, so Even Better TOML completes, explains and
validates both files. Adding a key: add its row, then `make config-docs`. A string row may carry
`.ipv4()` (a dotted quad, `tools/netcfg`'s rule); a node's subnet — `endpoint`'s `netmask` and
`gateway`, lowered beside the address — is judged by `tools/netcfg` in both sysmodel and loom2v and
reaches `driver/eth/netx_up.c` (application and bootloader) as `LOOM_NET_ADDR_DEFS` (docs/net.md). A someip
segment may state its `subnet` once and its members only a `host` number (`tools/sysmodel`
subnet.v), which is how `system_full`'s bench network (192.168.77.0/24) is ONE value; the
environment variable `BLOB_NET_SUBNET` replaces it per bench, the images that carry an address
record it (`net_sign` in `tools/tools.mk`), and sysgen writes the result to `gen-net.env`, which the
bench scripts read instead of keeping a copy (docs/net.md "Moving the bench network"). A node on
the segment that speaks no SOME/IP (system_full's connected unit, `tcu`) is a plain IP host,
`someip = false` on its endpoint: an address that moves with the rest, no port, nothing lowered for
the segment (docs/multi-node.md). A node built elsewhere says `built = false` on its `[[node]]`
(the tester, the chassis, `tcu`); that is what lets it hold an `nm` allocation — checked for range and
uniqueness and lowered into its gen file, with no runtime here (`tcu` on compute, its NM blobly_gw's).

## Build & test

```sh
make list                                  # list examples
cd examples/overspeed && make all           # generate + build (freestanding)
make vcan && (cd examples/overspeed && make run)   # run on vcan0
make example NAME=overspeed                 # same as `cd … && make all`, from root
(cd examples/system_full && make nodes)     # every node image, one job per core by default (-j1 serialises)
make lint                                  # no-alloc + isolation checks (MUST pass)
make demo                                  # backend harness on POSIX (or demo-threadx)
make threadx-cores                         # two cores, several ThreadX threads each (threadx-bench measures)
make -C examples/linux_two_core test       # a two-core node on the PC, a process per core
make -C examples/linux_eth test            # a node with CAN and Ethernet (NetX, SOME/IP, DoIP) on the PC; needs `make deps-blobly-py`
make -C examples/system_full/nodes/domain linux [CAN=vcan0]   # the H755's domain there, by its bench suites, and the blocks between its cores; needs `make deps-blobly-net deps-blobly-py` and gdb
make -C examples/system_full/nodes/telem linux   # and the H723's telem, on Ethernet, by its Lua suite and nodes/telem/test
make bench                                  # IOC transport + Loom dispatch benchmarks
make deps-blobly-net                        # blobly_net at the pinned commit: the bus tests' tester
(cd examples/overspeed && make test)        # on-bus integration test; BLOBLY_NET=<dir> for another blobly_net
make bus-test                               # ... of every host example (needs `make vcan`)
```

**The vector tables are checked against the silicon** (#360): `tools/vectab/vectab_test.v` reads
each part's `IRQn_Type` enum from its device header (ST's CMSIS header for an STM32H7, hal_nxp's
`S32K358_COMMON.h` for the S32K358) and requires every vector table a `board.mk` links
(`boards/common/vectors_h72x.S`, `vectors_h75x.S`, the bare `startup.c`) to span the part's full
range, each handler at IRQn + 16. It needs `make deps-cmsis` before `v test tools`; deps-cmsis
fetches the NXP headers too (`make deps-s32k3`, pinned, sparse).

**A Makefile never runs a repo tool with `v run`** (#313, #333): `v run` names its binary after
the tool's SOURCE path and deletes it on exit, so a `make -j` over a system's nodes, or two
examples generated side by side, exec one file and one dies with `No such file or directory`.
`tools/tools.mk` is the one rule instead — include it, name `$(TOOL_<name>)` as a prerequisite of
the rule that runs it, run it by that variable. Each tool is built once into the including
directory's `bin/` (atomically, by `scripts/build_tool.sh`) and rebuilt when any input changes:
every V file `-dump-files` reports (vlib's too), every C source and `#flag -I` directory
`-dump-c-flags` reports, a signature (the tool's own path, the V command, its binary,
`v version`, the tool's flags, `$VFLAGS`), `tools.mk` and the helper. The list lives in `tools.mk`;
`tools/loom2v/no_v_run_makefiles_test.v` changes each kind of input and asks make, pins that no
Makefile runs `v run`, and that including `tools.mk` leaves every default goal where it was.
**And nothing outside make compiles a tool of its own either**: `sysmodel.tool_binary(name)` is
the one way V code gets a repo tool — the system checks, sysgen, syscheck and the tests alike. Under
make it is the binary make handed over (`BLOB_TOOL_DIR`, set by the root Makefile's `gen-system` and
`syscheck`, which list every tool the run calls as a prerequisite); otherwise make is asked for
`bin/.tool-<name>` once per process, so a tool is compiled once and shared, never a private copy per
process or per test (three such builds were ~4 s of a ~5 s sysgen run).
The same goes for what an IMAGE transpiles: every `app.c` (and a bootloader's `boot.c`) depends on
what V compiled into it and how V was run — `$(call v_unrecorded,$(BUILD)/app.c)` among its
prerequisites (no record, remade), `$(call v_sign,$(BUILD)/app.c,$(TRANSPILE_FLAGS))` (the V command,
version, the rule's flags with its defines, `$(VFLAGS)`: a signature rewritten only when it changes,
as `tool_sig` is for tools), V run with exactly `$(TRANSPILE_FLAGS)` and `$(call v_dump,$@)`, `$(call v_deps,$@)` after it (a failed record removes
the C), `-include $(BUILD)/app.c.d` (`tools.mk`, `scripts/vdeps.sh`, the writer `build_tool.sh`
shares) — never a hand list of module directories; `scripts/app_deps_check.sh` (CI cross job, on a PR only when it touches a Makefile, a `.mk` or these scripts; on every push to main) pins
the rule's shape, that `tools.mk` is included before it, and asks make each way it can go stale
(a module, the recording rule, a missing record, another define).
And for what the C COMPILER reads (#375): every rule that runs it — an image's ELF, an `app.o`, a
bootloader's `boot.elf` — runs it as `$(call c_build,$(<CMD>))`, which compiles and then records
the same command's `-MM -MP` (`<target>.d`, `-include`d after the rule), with
`$(call c_unrecorded,<target>)` among its prerequisites. So `bootmap.h`, the board headers, the
forced `board.h`, `boot_gen.h` and a textually included backend (`can_fdcan.c`, `io_stm32.c`) are
derived from the compile, never listed (boot/boot.mk still names `bootmap.h` beside the app ELF —
for the LINK flags `boot_layout.sh` reads from it, not for a compile); a `-Wl,` group goes in a
variable (a literal comma splits the call). Each compiled source gets an empty rule in the record,
as `-MP` gives each header one, so dropping a source from the list remakes rather than stops make. The same script pins that no recipe runs `$(CC)` any
other way (an archive object runs it through `c_object`, below), that no such rule names a header, and
asks make's what-if (`-W`), with the target's generated C and objects held old (`-o`), that an edit
to `bootmap.h` (where the image reads it — every `[boot]` node's app and bootloader must),
`board.h` or `tools.mk` leaves each image stale. **How** the compiler is run is recorded too
(#382), as `v_sign` records a transpile: the rule's command is a variable (`ELF_CMD`, `APPO_CMD`,
`BOOT_CMD`) that the recipe runs as `$(call c_build,$(ELF_CMD))` and the rule signs as
`$$(call c_sign,$$@,$$(ELF_CMD))` — every flag, define and source, plus the toolchain as it
describes itself (`$(CC) -v`, the `cc1` it resolves, `$(AR) --version`, each run as written, so a
wrapper or a `VAR=val` prefix is no special case), in `<target>.sig`, rewritten only when it differs and
compared as written, never `strip`ped (whitespace inside a quoted define is part of the program, #395;
`tool_holds` allows only the trailing newline GNU make 4.3's `$(file <)` sometimes keeps) — so `DEBUG=1`, a `board.mk` edit
to `CAN_DEFS` or `SYSTEM_CLOCK`, or a link address remakes the image, and `c_build` refuses a command its signature does not record. `tools.mk`
turns on `.SECONDEXPANSION` for the `$$`: the signature is taken once the whole Makefile is read,
`CFLAGS +=` lines after an include included. The ThreadX/NetX/LVGL archive objects get the same
two records per object: `$(call c_object,$(TX_CMD))` compiles with `-MMD -MP`, the archive's
objects share one signature (`$$(call c_sign,$(BUILD)/tx,$$(TX_CMD))`), `$$(call c_unrecorded,$$@)`
asks for each object's record and `-include $(call c_records,$(TX_OBJ))` reads them; the archive
itself is made by the one `$(AR_CMD)`, as `$(call c_archive,$(AR_CMD))` signed by
`$$(call c_sign,$$@,$$(AR_CMD))`; every signature carries `c_object`'s own text, an archive's `c_archive`'s too. A `[boot]` node's app-slot link flags are asked of the whole
`$(CC)` as it runs, and its link refuses to run without them (`c_check_<target>` in `boot/boot.mk`)
rather than link at 0x08000000. An object's
record leaves out the pinned trees' own headers (`third_party/`, which move only with a pin — run
`make clean` after moving one): naming them made a no-op make in sysnode 2.5 s instead of 0.5 s. The same
script pins that shape, and asks make that another flag (`MCU`, and `DEBUG=1` where a Makefile
has one) leaves each image and one object of each archive stale, the unchanged command current —
and so does a string-literal define differing only in its whitespace (each generated C too), and
another `AR_CMD` or `c_archive` each archive, its objects held old.
Host builds are unaffected: their `build` target is phony and V recompiles everything.

**`[display]` needs LVGL: `make deps-lvgl`**, which `make deps` deliberately does not run (a
sparse, pinned fetch, ~33 MB into the ignored `third_party/lvgl`); CI's cross job runs both. A
node with `[display]` (today sysnode) gets a display thread below every other thread
(`tools/loom2v/gen_display.v`, `boards/h735dk/display.c`); docs/display.md has the design and the
measured cost.

Examples use classic CAN (`[bus] fd = false`) so blobly_net (classic) can drive
them; the driver picks classic vs CAN-FD from that flag. Integration tests live in
each example's `test/` (a blobly_net project, and Lua or Python suites), run by `make test`. **New ones are in
Python** (docs/testing.md rule 2): `test/test_*.py` under pytest with blobly_net's package, `make deps-blobly-py`,
starting the node themselves; overspeed's is the example, and linux_eth's for a node on Ethernet. CI runs the suites
on vcan by `make bus-test` (its runner's kernel has vcan as a module), linux_eth's in the cross job.

**Unit coverage is a ratchet** (`tools/cover`): `make coverage` runs the host tests of the image
code (`comm driver ecu loom nvm bcrypto boot`; `tools/` is build-time and not measured)
under V's `-coverage` and writes `docs/coverage.md` — statement coverage per file, **own** (only
the tests in the file's own directory, its V module) and **any** (every test). Commit it with the
change: CI's `make coverage-check` fails on a file whose own coverage dropped below the recorded
value, and on the file being stale, so a drop lands only as a diff the review sees.
`-no-skip-unused` is required — without it V drops a function no test calls from the build, and
the report cannot tell "not tested" from "not built". Points are joined by LINE across builds,
since each test build instruments a file with its own point list. Statement level only: V
records no branches. About 50 s with four jobs, the runner build included. The run sets `VTOOLS_NO_CACHE=1`: the pinned V
builds `v test`'s own runner with `-prod` for each set of test flags and caches it, and the fresh
coverage directory of every run is a new set (vlang/v 8f41bbfc63; vlang/v#34573 leaves it out),
so cached it would cost about 40 s more per run and leave a runner binary in `~/.cache/v/tools`;
uncached, the runner is built plain in about 10 s. CI's unit-test step IS this run (the image code's
tests run once, instrumented), plus a plain `v test tools` — the pinned V compiles the
`tools/loom2v` tests under `-no-skip-unused` (an unqualified `seed_len` in `comm/diag`'s generated
C, vlang/v#31391, is fixed in it); folding `tools/` into the instrumented run is #507.

### CI — what is and is NOT gated

`.github/workflows/ci.yml` runs on **pushes to `main` and on pull requests** — a push to a
feature branch runs only `guard`, so a green tick there is the identity check, NOT the test
gate. Open the PR to get one.

ci.yml's two jobs (`test`, `cross`) run on **`ubuntu-24.04`**, pinned rather than `ubuntu-latest`: 24.04 is the supported
floor, and when `ubuntu-latest` became 26.04 (2026-11) it broke the build under every open PR at
once — gcc 14 refused a missing prototype (#438), and GNU make 4.4.1 exported `app_deps_check.sh`'s
command-line `c_archive` into `$(shell)`, where it stopped make (#439; the script now asks its recipe-macro
what-ifs as `--eval=override ...`, which no make exports, so make 4.3 in CI and 4.4.1 answer alike, and
`tools.mk` `unexport`s those macros for a person who gives one on the command line). Moving to a newer
image is its own PR.

It runs more than the four you would run by hand: host unit tests (the image code's through
`make coverage-check`, then `v -cc cc -nocache -enable-globals test tools`), `make lint`,
`make check`, `make trace-check` (not `make trace`; it also holds `requirements/gaps.toml` — the
uncovered and above-QM-unverified requirements — to exactly what it computes; it runs after the
steps that run tagged tests and reads their results from the output they keep in `$TEST_LOG`,
running only a file that did not pass there, #409), `syscheck`, `v -cc cc -nocache -enable-globals test
examples`, per-example host builds with generation, and a repo-wide **"Generated outputs are
fresh"** gate. The last one is the usual surprise: a stale committed `gen/` output passes every
local command and fails CI. Re-run generation before opening the PR.

**Which `[trace]` shapes generate.** loom2v emits a host trace runner for **one** partition
(single-core, `examples/trace_demo`), for **two** (`tools/loom2v/testdata/trace_multicore`, #270 — one dump
owner plus one satellite core, with a system-wide freeze so both windows cover the same instant),
for a **COM bridge plus one app partition** (`tools/loom2v/testdata/trace_comm`, #191 P3b — the bridge
owns the trace bus and the module, the app partition is the satellite), and on a **bare-metal
target** the superloop itself is the single-core runner (`examples/h735_app`, P3c-0 — one
partition, no bridge, `level = "fb"`, on the telemetry bus). An enabled `[trace]` on
any other shape **fails generation** rather than warning and building a silent no-op, naming the
one condition that tripped: partition count (three has no import slot — `TraceModule` holds
exactly one satellite), a bare-metal target with a second partition or a bridge, an eth trace bus, a bridge riding the trace bus
itself (the same-bus piggyback), a second bridge bus, a bridge sharing a core with the traced app
partition (a dump block header carries a core id, so two lanes on one core are indistinguishable),
or a two-lane trace with no `dump_fc` — only the ISO-TP block path carries a per-window header, so
the raw record stream would dump the owner's ring and drop the satellite's in silence. So a config
either gets trace or gets an error.

The dump owner is an **app partition — or the COM bridge that owns the trace bus** (P3b), never a
separate bus thread — that is what keeps the protocol in the platform: the owner's ring is then
`TraceModule`'s own buffer, so `handle_cmd`'s arm/stop/dump and the status counts act on a real
producing ring and only the satellite is imported. A bridge owner's lane comes from
`trace.thread_hook` (`note_thread`): it dispatches a COM drain, not FB handlers, so `fb_hook`
never fires for it and its swimlane would otherwise be empty. And note `run_profiled()` **accounts the pass itself**; a generated loop that calls
`sched.account()` after it charges every pass twice (that bug reached `trace_demo`, fixed in #270).
Note the
host still fills absent manifest frame rows with 0x7E2..0x7E6 defaults (#252 item 2), so "no rows"
does not yet read as "no trace" on the blobly_net side.

**The manifest carries an identity the image reports** (REQ-TRACE-012): loom2v hashes the
manifest's rows (FNV-1a 32, `manifest_ident`), writes it as the `ident,0x…,-` row at the head of
`# trace frames`, and bakes it with the `# fb.handlers` row count into every trace runner
(`set_ident` after the `TraceModule` init, all five shapes); `op_ident` (8) is answered by the
module from any core mask, never by a ring. A manifest is a build artifact like the ELF: one
generated before the image it is read with names lanes by the old numbering (domain after #434
read "handler 3..32"), and only this makes that visible. `trace_ident_test.v` holds every
committed trace example's manifest, ident row and runner to the same value.

**Also gated now:** the cross builds, the STM32H7 boards' and the S32K358's — **every image, ThreadX
and NetX Duo included** — in their own CI job (still named `cross • bare-metal STM32H7 images`,
since branch protection requires that name): apt's `gcc-arm-none-eabi` plus `make deps` (its
sources, hal_nxp's S32K358 headers among them, in about ten seconds of cloning), then 15 images in
a few minutes (11 STM32H7, 4 S32K358) — 11 applications and the bootloaders of the four `[boot]`
nodes (the loop visits 12 directories: `system_full/` builds its nodes) — and the three 32-bit PC images of
`linux_two_core` and `linux_eth`, whose Makefiles name arm-none-eabi so that this job, which has ThreadX, takes them. Every
image also goes through `scripts/check_exclusives.sh --board <its BOARD>`: a board's `board.mk` states
`MCU_EXCLUSIVES` (`boards/common/mcu_features.h`), 1 on the STM32H7s, whose `ioc_swap` and
`blob_cas_u32` use LDREX/STREX, 0 on the S32K358, which masks interrupts instead and whose images may
hold no LDREX/STREX/CLREX (nor may an example that names no board); and the job runs `scripts/jlink_test.sh` and `scripts/check_exclusives_test.sh`.
Two passes, generate-then-build: a
satellite image like `domain_m4` has no `gen` target because its OWNER's generation writes the
`xcore_gen.h` it includes, so a from-clean build in directory order reaches it first and fails. Each one ends in
**`scripts/lint_vinit.sh`**, which the example Makefiles invoke and which can only run on the
freestanding path: V compiles a `__global`'s field defaults into `_vinit()`, a bare-metal image
never calls it, and those fields then read 0 on target — four bench casualties before that
script existed, and nothing in CI ran it until now. It reads `_vinit` as V3 writes it and refuses a file
without one: written for V1's form, it had passed every image unread since the move to V3, and its test
now runs the V at hand.
And every ThreadX image's link ends in **`scripts/check_app_reach.sh`**: it follows the calls from each
handler or service that runs without privileges and refuses an address of RAM outside its thread's memory, a `const`
that V keeps in RAM (a string, an enum's value, anything computed) in `app/` or a module it calls among them.
An image of a two-core board's second core has one MPU fence around it: the H755's CM4, the helper core
(docs/memory-protection.md "The helper core"), and the S32K358's CM7_2 ("The second core of the S32K358"), which
reaches no register of the chip but its CAN controllers (`BOARD_SAT_CANS`, from loom2v's `LOOM_SAT_CANS` in both
images' `gen/loom_build.mk`), its side of message unit 2 (`mu2.h`: the doorbell, and the restart it asks of CM7_0)
and, read only, the time base and the clocks. Its link also ends in **`scripts/check_fence.sh`**: it reads the fence out of the image and refuses
code that uses an address outside it, by the names in the board's `closed.txt` (`BOARD_SAT_CLOSED`); `loom2v` and the H755's board files refuse
the configuration the helper core cannot have (`tools/loom2v/helper_core_test.v`). `scripts/fence_check.sh` runs
the CM4's image inside its fence on QEMU's `mps2-an386`, from a copy of the tree (`scripts/scratch_tree.sh`) whose
addresses are that machine's (docs/simulated-board.md).
And each build log goes through **`scripts/check_implicit_wide.sh`**: a C function the V code
declares returning u64/i64/f32/f64 that gcc saw with no prototype is truncated to `int`, which is
how `board_now_us()` made every target's `now` go negative 35.8 minutes after boot (the fix is the
`-include board.h` in each `boards/*/board.mk`). No image is compiled with `-w`: V3 declares every
`fn C.` function itself unless the declaring module has a C `#include` (it then trusts the header),
so a generated `gen` module carries none — bulk.h is `comm/bulk`'s.
The job then links two shapes no committed image has (`scripts/glue_link_check.sh`, in a scratch
copy): a **multi-thread gateway** (sysnode plus a second app thread, and a queue between the two), and
**domain with its satellite**, their complete ecu.toml (`gen-domain.toml`) extended with **signals between
two threads** of each core (`tools/loom2v/gen_xthread.v`: a byte-IOC
cell a signal of up to 4 bytes, one a reader thread for a wider one; one writer thread; a satellite's
image then writes its own `gen/ioc_cells.h`, so its Makefile puts `-Igen` before its owner's gen),
**event queues**, one fed by CAN and one between threads, **queues between the cores**, a second service
with a pool to the first, and a pool between the cores that platform code drains on the comm thread. Every
ThreadX image links ONE generic glue, `boards/common/comm_glue.c`, and its board's CAN Rx glue,
which the board names (`BOARD_CAN_GLUE` in board.mk: `boards/common/comm_glue_fdcan.c` on the
STM32H7 boards, `boards/s32k358frdm/comm_glue_flexcan.c`), both through `gen/loom_build.mk`'s
`LOOM_GLUE_SRCS` — never named in a Makefile. Either serves three controllers, FDCAN1..3 or
FlexCAN0..2, a bus's index being the driver's name for it; on the S32K358 a controller's MC_ME gate says
whether the board serves it (board.c opens it, `blob_can_open()` refuses a closed one: docs/s32k358.md
"The CAN controllers"). The cells of signals that cross threads are beside it:
`boards/common/ioc_pool.c` (scalars) and `iocb.c` (structs), one implementation over `ioc.h`, sized to
the node by the generated `gen/ioc_cells.h` (so an owner image needs `-Igen`): no fixed pool, and
nothing rounded to a cache line, since one core's threads share its cache (docs/multicore-perf.md
"What a signal costs in RAM"). A node's own C (shell commands, the H755's
satellite release) is its `target_ext.c` and redefines nothing of it
(`threadx_makefiles_test.v`, #359).
The two halves of a two-core board's shared window are on the same list — `$(BOARD_XCORE_OWNER)` /
`$(BOARD_XCORE_SAT)` (`boards/common/xcore_owner.c`, `xcore_sat.c`: one implementation over one
layout, `boards/common/xcore_map.h`, which each board's `xcore.h` includes once it has said where the window is;
declared in `boards/common/xcore_api.h`). The layout is two halves, one per writing core, and a buffer pool two parts, each in
the half of the core that writes it (REQ-MPU-018, REQ-BULK-005): a new cell goes into its writer's half, and both images are
flashed together when it changes. Beside them is the doorbell a satellite rings when
it moved a buffer of a shared pool, `$(BOARD_DOORBELL)`, one file per board, else
`boards/common/doorbell_none.c` (docs/xcore.md "The doorbell") — each picked by the symbols the
generated code declares — so a satellite Makefile lists `$(LOOM_GLUE_SRCS)` too and remakes
`gen/loom_build.mk` from the owner's gen (docs/multi-image.md "Owner → satellite signals").
Nothing read from that window is an address, a count or a size until it is checked against this
build's own (REQ-MPU-017, REQ-EVQ-009, docs/xcore.md "Three handshakes"): a writer is passed its
channel's width, `evq_fill` is the one rule for a queue's head and tail (each side puts right the one it
writes, `evq_head` / `evq_astray`), and a loop over a queue ends after its depth.
A CAN bus whose `core` is a generated satellite's is driven THERE (REQ-PLACE-012, `tools/loom2v/gen_satcomm.v`,
docs/multi-image.md "A bus on the second core"), on a board whose board.mk says `BOARD_SAT_CAN = 1`
(the S32K358's): the satellite image gets a comm thread from the owner's own rx / tx templates, built
on a VIEW of the node (`sat_view`, `m.view`; the owner's is `''`), and its codec from
`tools/dbccodec`, which dbc2cfg emits through too. Each core decodes the frames its FBs read; a frame
for the other core crosses whole in an `xevq` ring, a comm thread at each end, so every E2E, SecOC,
DID and counter is the owner's; 0x28 and NM reach it in one word (`sat_bus_gate`), and such a node
serves 0x28 for all networks only (`Server.all_networks`). Diagnostics, NM, telemetry, trace, shell
and routes stay on the owner's buses, refused by name elsewhere. Such a bus is refused with
`[target] core_protection = false`. `linux_two_core` has one, which its test drives; no board's example does
until that protection holds CM7_2 (`glue_link_check.sh` builds the S32K358's two images with one).
The same two files carry the lifecycle's cells (`xcore_owner_nonce`, `xcore_life_*`, `xcore_sat_boot`;
the boot identity rides the clocks-ready release, `xcore_clk_release(id)` in `xcore_map.h`):
an owner of a generated satellite runs `ecu.Coordinator` on its comm thread (else its first FB
thread) and every generated satellite serves it from its first thread, each core acknowledging startup
once all its FB threads have done their init (`tools/loom2v/gen_life.v`, `[lifecycle] transition_ms`);
an owner whose satellite is hand-written runs none across cores. A one-core ThreadX node with NM
runs the same manager at n = 1, with no cell and boot identity 1 (`life_on` / `life_across`). The domain's
`bench_test.sh` step 6 reads them on silicon. A time taken in a ThreadX image's `boot()` is not on the
threads' timeline — the low-level init clears the cycle counter `board_now_us` reads — so the
startup command is timed from the comm thread (`Coordinator.start`).
The same list carries `boards/common/boot_handoff.c` into a node that declares **`[boot]`** — it
runs behind the bootloader, so its server's `0x10 02` is the programming handoff (answered, then
the boot request cell and the reset by 0x11's path; docs/bootloader.md "App → boot, as built").
That file includes the board's `bootmap.h`; on a board with none the build stops there, naming
`[boot]`. A `[boot]` node's `gen/loom_build.mk` also includes **`boot/boot.mk`**: the ONE boot
manager program (`boot/target/main.v`, `boards/common/boot_glue.c`) built for that node from its
`[isotp]` and `[boot]` keys (`gen/boot_gen.h`; its message buffers are one block sized by `[isotp]
max_message` through the `boot.bufs` layout, which the image carves it by too) and its board's `bootmap.h`, the application linked
at the app slot, `make image SW_VERSION=<n>`, and `make flash` = boot + factory image
(`threadx_makefiles_test.v` pins that). The system_full CAN nodes all run that way, so
**`make flash` on domain / sysnode / zone_a writes the boot at 0x08000000 and the app at
0x08020000** — not one image at 0x08000000 any more — and ends with `scripts/stlink_release.sh`, since
st-flash leaves debug bits that halt the node at its next crash or reset (docs/lifecycle.md). After three failed starts
in a row the boot manager stays and tries the application once a minute (REQ-BOOT-021, docs/bootloader.md "An application
that cannot start"): the start cell in `bootcell.h` (`BOOTCELL_START_ADDR`, one per `bootmap.h`), a crash record's
`CRASH_W_NEW`, and `boot_running` in the comm thread's pass, which clears the cell after 10 s — so a bench script that
crashes a node more than twice within 10 s of its starts gets the boot manager, F181 = 2. A `[boot]` node with **`[doip]`** gets a
bootloader that is its DoIP entity too (`BOOT_DOIP := 1` in `gen/loom_build.mk`): the decision and
the jump stay kernel-free, the stay path enters ThreadX and runs the application's own network seam
(`driver/eth/netx_up.c`, `doip_netx.c`, the loop in **`driver/doipnet`**, shared with the
application, which also shares `doipnet.serve_mailbox` / `drain_tx`), linked from the node's
`TX_A`/`NX_A` (`boards/common/boot_net.c`). sysnode's boot is
~90 KB of its 128 KB sector that way (37 KB bus-only); `boot/target/serve_{d,notd}_boot_doip.v` are
the two variants of the serve loop. zone_a's NvM journal (its persisted fault memory) is
flash sectors 6 + 7 (`boards/h723/bootmap.h` NVM_*, outside the app region, which is sectors 1..5) and
holds its persisted fault memory and its `SteerLimit` parameter: `make flash` never erases it, so DTCs
and coded parameters survive a reflash — clear DTCs with 0x14, recode a parameter with 0x2E
(`test/param_zone_a.lua` leaves it at 360). sysnode's H735 has the same map (app sectors 1..5, its
journal sectors 6 + 7, `boards/h735dk/bootmap.h`), its journal holding the 0x27 failed-key state —
every node that performs 0x27 (or 0x29, whose failed proofs it counts too) declares `[nvm]` (docs/diagnostics.md §3.1); a bench H735 whose boot
predates that map needs `make flash` (boot included) and sectors 6 + 7 erased once.

**CI pins the V compiler, and it is V3**: the commit in `.v-version` (today master `a9c119a`,
vlang/v#34415, which releases the closure in slot 0 of every closure page after the first —
before it, that slot was never freed — with a vc bootstrap built with it; vlang/v#30552,
in every pin since `0535623`, leaves the errno accessor to a `-target-libc-headers` target, where
every master commit since vlang/v#30215 had declared it beside newlib's `int *` and none built the
firmware), built from source with
the vlang/vc bootstrap pinned in `.vc-version` (a vc at or before the pin that
`scripts/v_toolchain.sh` has built it with) — keep it the pair blobly_net pins, moved in both repos
together, so one `~/v` builds both (`.github/actions/setup-v`, `scripts/v_toolchain.sh`, both from blobly_net, tested by
`scripts/v_toolchain_test.sh`). CI sets `V_MACOS_V3_NO_FALLBACK=1`: without it a program V3 cannot
build is silently rebuilt by a downloaded V1 compiler; and `VFLAGS=-nocache`, because V3's module
cache (on by default since `ea5156d`) makes our compiles slower, not faster — set both locally too.
Source builds broke before (2026-09-08,
master's own `unknown module builder`) because `make` cloned vc's default branch; with the
bootstrap pinned and `make local=1` nothing moves under it. Bump both pins together, here and in
blobly_net, and re-run the
full local gate on the new compiler — the host suite AND the 15 cross images. Run the host suite with
`make unit`: V3's test runner allows one parallel job per 8 GB, three on a 32 GB machine, while a
compile here peaks near 1 GB, so `make unit` sets `VJOBS` to the core count (CI sets 4). Your local V does
**not** have to match the pin, but it usually explains a local/CI disagreement — `make v-pin`
compares the commit.

**What V3 needs from a bare-metal image** (each pinned by a test or a gate):
- every freestanding transpile passes **`-arch arm32`** — V3 sizes `int` by the target it writes C
  for, the 64-bit host's without it — and **`-target-libc-headers`**, or any `#include "x.h"` pulls
  V3's hosted preamble (`dlfcn.h`, `pthread.h`) that newlib does not have — and
  **`-bare-builtin-dir osal/vrt/bare`**, an empty directory, or V3 compiles `vlib/builtin/linux_bare`
  in (a Linux process's `_start`, syscalls and dlmalloc heap, whose `malloc` family collides with
  `osal/vrt`'s) (`tools/loom2v/no_v_run_makefiles_test.v`);
- the image enters at **`blob_entry`**, exported from its `main.v` (`@[export: 'blob_entry'] fn
  entry()`): V3 emits no `main__main` and wraps `fn main` in a hosted C main (a `VEXE` setenv,
  `_vinit`), which `crt0.S` must not call;
- **`osal/vrt`** supplies the hooks V3's freestanding builtin declares and nobody defines
  (`bare_print`/`bare_eprint`/`bare_panic`/`bare_backtrace`/`__malloc`; also `__malloc_align`,
  which V's `memdup_align` calls with no declaration (vlang/v#34571), so our `@[export]` is both
  its definition and its prototype; and a nil `malloc` family so newlib's heap is never linked;
  `libc_stubs.h` defines `exit` (a stop, like `bare_panic`), `getenv` and `setenv`, whose newlib versions linked its stdio and allocator); each `main.v` imports it as `import osal.vrt as _`;
  `boards/common/board.h` defines `_Thread_local` away (no thread pointer on target);
- **no allocation is reachable** (`scripts/check_no_heap.sh`, every ELF in the cross job): V3 moves
  a local to the heap when its address reaches a call it cannot see through, and copies a fixed
  array into a dynamic one for `.any()`. Thread-lifetime state the scheduler or a callback keeps a
  pointer to lives in bss (`g_appmem_<owner>`, `g_st_<owner>`, `g_sched_<owner>`, `g_comm_rx`), and
  `can.Channel.recv` copies out of its own locals, never handing C an address into the caller's
  frame. `-warn-about-allocs` on a transpile names each local V3 moved. The HOST examples' generated
  code is held to the same (`scripts/check_host_allocs.sh`, the host job): a host thread's state,
  scheduler, trace ring and receive frame are `__global`s too, and so are the satellite's trace
  buffer and capture that run() hands its threads (`thread_globals` in loom2v);
- a C struct V declares (`struct C.bulk_t`) has a TAG in its header: V3 emits `typedef struct x x;`;
- a generated global read by NAME over SWD (`g_trace_ring`, `io_startup_faults`, the comm thread's
  counters, the NvM journal and its per-signal globals — `swd_names` and `swd_name` in
  `tools/loom2v/gen_trace.v`) is declared through `exported_global`, on
  its own line under `@[export]`: V3 calls a module's global `gen__<name>`, which no bench script
  or debugger asks for (`tools/loom2v/swd_names_test.v`).

**Not gated — verify these yourself:**

- **Anything on real silicon.** Bench results go in `requirements/verifications.toml`. Everything
  that can be *built* on a runner now is.

**`make hwtest` FLASHES BOARDS.** It runs every `examples/*/bench_test.sh` **and, since #280, every
`examples/*/nodes/*/bench_test.sh`** — a system example's nodes are standalone build dirs with no
Makefile above them, so the old glob never reached them. Each script flashes its own image before
asserting over SWD, so running the group reflashes whatever is attached; a script exits 2 (SKIP)
when its board is absent, so a partial bench still passes for what IS present.

Know five things before running it on the bench:

- **`examples/system_full/nodes/domain` flashes TWO banks** — on the CM7's, its bootloader at
  `0x08000000` and the factory app image at `0x08020000` (`make flash` = boot-flash); its CM4
  satellite at `0x08100000` — and needs `BLOB_H755_SERIAL` to do so. Neither H755 script will
  flash without that serial: the ST-LINK dev-type (`STM32H74x_H75x`) cannot tell an H755 from an
  H743/745/753, and these tests are destructive.
- **Both H755 scripts target the SAME physical board** (`h755_io_analog` and `system_full/nodes/domain`),
  each flashing its own image. The board is left holding whichever ran last — `domain`, by glob
  order — which is the right resting state for a system_full bench, but it means the group is not
  idempotent with respect to what is on the board.
- **`h735_app` targets system_full's sysnode board** and does not flash sysnode back, so reflash
  it (`examples/system_full/nodes/sysnode`) afterwards for a system_full bench. Flashing needs
  `BLOB_H735_SERIAL` (an H735 and an H723 report the same chip id). It always flashes and reads
  its frozen trace ring straight out of RAM — the ring arms at boot and the overrun trigger
  freezes it, so it needs only st-flash, no CAN and no OpenOCD.
- **`h735_extmem` flashes the same board**, given the same `BLOB_H735_SERIAL`, and also erases and
  writes the last 64 KB of its external NOR flash. It tests both external memories
  (`boards/h735dk/hyperram.c`, `norflash.c`) and reads the result over SWD. Reflash sysnode
  afterwards here too, bootloader included.
- **`system_full/nodes/telem` flashes only given `BLOB_TELEM_SERIAL`** — a telem-specific variable,
  because the bench H723 is usually **zone_a**'s board and `make hwtest` passes `--flash` to every
  script; without it the script skips. Set it, and reflash zone_a afterwards for a CAN bench. It
  probes over UDP from the Windows host (powershell.exe, an Ethernet link — the H723's RJ45 must
  be on the LAN), binding the tester's port and sending first.
- **`examples/s32k358_can` and `examples/s32k358_threadx` flash the FRDM-A-S32K358 only given
  `BLOB_S32K358_SERIAL`** (the J-Link's S/N, decimal), through `scripts/jlink.sh` alone. Each skips
  when the variable is unset, when that J-Link is not on USB, or when the chip does not read part
  358. That part check is itself a J-Link session running SEGGER's S32K3 script, not yet known to
  be harmless to another board, so never set the variable to a probe wired to anything else. Each
  overwrites the factory image at 0x00400000 (`s32k358_threadx`, a `[boot]` node, flashes its
  boot manager there, its application at 0x00420000 and `examples/s32k358_cm7_2_app`, the second
  core's half megabyte at 0x00480000);
  `docs/s32k358.md` says how to restore it. Their bus
  checks (`test/can_bench.sh`, `test/bus_bench.sh`) are separate scripts, run by hand with J15 on
  the adapter `BLOB_S32K358_CAN` names; `make hwtest` runs only the SWD ones.
  `examples/s32k358_threadx/nvm_bench.sh` is by hand too: it calls the image's flash driver and
  journal through GDB, writes data-flash sectors 9..15 and the journal (two burned slots and a
  turnover a run), and with `--erase-journal` empties the journal.
  `examples/s32k358_threadx/boot_flash_bench.sh` is by hand as well: through GDB it has the boot
  manager erase the whole application slot and program `build/app.img` back through its own UDS
  server, so a run cut short leaves the board in its boot manager with no application (run it
  again, or `make flash`).

The two H755 scripts need no CAN adapter, but they need more than one SWD tool, so install both:

- **domain** reads the trace ring straight out of RAM with `st-flash read` — the exec-hook recorder
  captures from reset, so there is no arm command to send and no bus involved. Same technique the
  bench serial map uses for `g_cpu_mhz`. Its service on the CM4's blocks is checked by
  `model_detail_bench.py`, which the script runs and which needs `gdb-multiarch` for the ELF's fields.
  Its analog input and its 20 kHz PWM are checked last by `io_regs_bench.sh`, with **OpenOCD**.
- **h755_io_analog** uses **OpenOCD** too, to halt the target and read TIM1 / ADC1 / DMA1 registers
  and the IOC cells. A missing OpenOCD fails both with nothing to do with the board. It is the
  example `io_regs_bench.sh` replaces: it goes once that has passed on the board (ROADMAP.md).

The S32K358 needs a third tool: a SEGGER **J-Link** (`JLinkExe`, `JLinkGDBServerCLExe`; V10.10a on
the bench), never st-flash, and only through `scripts/jlink.sh`. `docs/s32k358.md` has the detail
and the sources:

- **`BLOB_S32K358_SERIAL`** names the probe on every call, because it moves between boards.
- **JP11 out**, the J-Link on J9 through SEGGER's 19-pin adapter. Fitted, JP11 powers the board's
  OpenSDA, which holds the SWD lines, and the debug port does not answer at all.
- **usbipd with `--auto-attach`**, left running (`usbipd.exe attach --wsl --busid <id>
  --auto-attach`). A J-Link firmware update re-enumerates the probe, and without it Windows keeps
  the probe and the update fails.
- **A default connect writes RAM**: SEGGER's S32K3 script fills ECC RAM with 0xDEADBEEF (32 KB of
  ITCM, 32 KB of DTCM, 16 KB at 0x20400000) and halts the core. An image keeps nothing there, and
  jlink.sh's `probe`, `read`, `mem` and `write` attach instead (`ForceAttachTarget=1`: no halt, no fill;
  `SetRestartOnClose = 0`: a halted core stays halted when the session closes).
- **What it refuses** (exit 2, before the probe is touched): anything but an ARM ELF, a segment
  outside board.mk's `JLINK_FLASH_RANGE` (code-flash block 0), an image without its IVT, flash or
  reset through a core other than CM7_0, a `write` anywhere but the SRAM. UTEST is one-time programmable and J-Link has programmed
  it since V8.28; the SBAF/HSE firmware lies above block 0. There is no erase command. It trusts no
  exit status alone: a session passes only on its log.
- **The DWT counts only while a J-Link is attached.** J-Link writes DEMCR 0 when a session ends,
  so TRCENA is clear and CYCCNT stops (reading 0 to the image) until the next connect resumes it
  (seen on the bench). So the board's `board_now_us()` runs on STM_0, on the 16 MHz crystal, not
  on CYCCNT, and neither does its trace (`TRACE_CLOCK_ADDR` in board.mk: trace_hooks.c stamps from
  STM_0's count); the shell's `bmc` turns the counter on itself for its measurement.
- **A core held by a debugger is a silent one to the other.** With the watchdog on, a GDB session on CM7_2's
  port has CM7_0 restart the chip after 100 ms (docs/watchdog.md "What is not counted"). `jlink.sh write`
  changes one word of a running image with neither core halted, which is how `bench_test.sh` hangs CM7_2.
- **One session at a time.** Every jlink.sh call holds a per-probe lock, but two sessions'
  scripts still interleave their calls: never drive the J-Link from two sessions at once, as
  with st-flash.

Plain **`v test .` at the repo root looks broken** — it walks into `.claude/worktrees/` and runs
duplicate copies of every example e2e test concurrently. Test the real tree instead
(`make deps-cmsis && v -cc cc -nocache -enable-globals test comm driver tools ecu loom nvm bcrypto boot examples`), which is
what CI does. deps-cmsis brings hal_nxp's S32K358 headers too, which `tools/vectab` reads.

### Commit identity (enforced)

Every commit must be **authored** by `marten.hildell@gmail.com`; the committer may also be
`noreply@github.com` (GitHub rewrites it on a web squash-merge). `.github/workflows/guard.yml`
fails the build otherwise, and also auto-closes external PRs while the project is in its design
phase (see `CONTRIBUTING.md`). Install the local hooks so it fails in a second instead of after a
push: `git config core.hooksPath .githooks`.

**Commit MESSAGES may not carry email addresses either.** The rule above covers *who* commits;
the message body is checked separately, because an address written into one is permanent — it
survives branch deletion, `git log` and code search index it, and removing it costs a rewrite of
every branch that carries it (GitHub's PR refs keep it even then). Only the maintainer address
and bot trailers (`Co-Authored-By: … <noreply@anthropic.com>`, `noreply@github.com`) are allowed.
Describe an address instead of quoting it — "a non-maintainer work address". The hooks cover both
the ordinary commit path (`commit-msg`) and cherry-pick/rebase (`pre-push`), which git does not
route through `commit-msg`.

## Working rules

The loop, in this order — not a subset, and not a different order:

1. **Build it**, and verify it the way the change is actually used (on target or in the sim,
   not just "it compiles").
2. **`/code-review high` on the branch.** Self-run, high effort — not the billed cloud
   `/code-review ultra`, which only the maintainer triggers. Anything the self-review finds is
   found for free; each codex round is a ~10-minute wait. blobly_net#84 ran to nine rounds and
   34 findings without one, and its repeats — a lookup standing in for an identity four times,
   a policy centralised and then duplicated a round later, an unlocked read of state another
   thread replaces — were all visible in the diff without running anything. Look for exactly
   those, plus any claim in a doc the change just made false.
3. **`scripts/codex_local_review.sh`** — codex on this machine (`gpt-6.1-sol`, high effort, about
   10 minutes; `--astra` for a risky change) over the committed branch. It refuses a dirty tree,
   because the review runs the tests in it, and prints its findings. Fix them, then ask GitHub:
   each GitHub round is a ~10-minute wait, so anything a local review can find is found for free.
   Its prompt asks for every defect, on purpose: `codex review`'s default prompt reports a short
   list and misses most of what GitHub's codex finds. It does NOT replace `@codex review`, which
   still finds defects that need protocol knowledge, and a clean local run proves nothing. Its
   P3s include out-of-range inputs; an input no caller can produce is not worth code to refuse.
   It runs the first codex CLI that actually runs (`$CODEX`, else PATH, else the VS Code
   extension's copies newest first); `--check-codex` prints which, and exit 3 means none does —
   reload the Codex extension (pinned by `scripts/codex_local_review_test.sh` in CI).
4. **`@codex review`**, iterated until clean before merging. Before the first request run
   `scripts/review_preflight.sh`; start every round with `scripts/request_codex_review.sh <pr>
   --post` and watch it with the command that prints. Do not hand-roll the polling.
5. **React 👍/👎 on every finding, and answer every thread** — see below. A round is not handled
   until each of its findings carries a reaction and a reply.

Three things that make the loop work:

- **Watch each round with a TRACKED background job**, never a detached shell (`( ... & )`). A
  detached watcher fires into nothing and the round sits unread — that happened twice in one
  session, once for over an hour. Run the `scripts/codex_review_watch.sh --state ...` line that
  `request_codex_review.sh` prints; it already matches the verdict by the head SHA codex names
  rather than by wording (phrase-matching missed "Didn't find any major issues" more than once).
- **Work in a worktree, never the main checkout.** `git worktree add .claude/worktrees/<name> -b
  <branch> origin/main` — **fetch first** (`git fetch -q origin`): naming a remote-tracking ref
  does not contact the remote, so a checkout that has not fetched since `main` advanced branches
  from a stale local value and silently omits landed work. And WITH the start point, or it
  branches from whatever the shared checkout is on — the very state this bullet warns about (it
  is detached today, and local `main` lags origin). Sessions run concurrently, and a second one that finds the shared checkout on a
  foreign branch, or mid-rebase, loses work that was not its own. The main checkout stays clean
  for reading and for merges. (It is also why `v test .` at the root misbehaves — see Build &
  test.) On hardware: never flash the bench from two sessions at once.
- **Update this file in the PR that lands the work**, especially new modules or a changed
  build/flash step. A guide that drifts is worse than none: it gets believed.
- **A diagram is edited in its script, never by hand.** Every `docs/*.drawio.svg` is drawn by a
  script in `docs/diagrams/` (`python3 docs/diagrams/<name>.py docs`; `drawio.py` is the
  generator: plain SVG plus the mxfile draw.io opens), and `scripts/diagrams_check.sh`, in CI,
  fails when a committed SVG differs from what its script draws.

### Polling a codex review

A watcher that reports "nothing" when something is waiting is worse than no watcher. Every rule
here exists because a silent version of it lost a review. This repo keeps no status log; the
incidents are written up in blobly_net's `docs/history.md` (2026-08-12).

**Do not hand-roll the polling in a shell fragment.** `scripts/request_codex_review.sh <pr>
--post` is a thin wrapper over `scripts/codex_review.py`: it posts the request, records the PR
head SHA, records the request-comment marker and fresh baselines for each GitHub id space, and
prints the `scripts/codex_review_watch.sh --state .claude/reviews/pr-<pr>.env` line to run as a
tracked background job. `scripts/codex_review_unanswered.sh <pr>` closes the round out by listing
findings nothing replies to. The watcher reads the verdict channels as GitHub JSON rather than
shell-scraped text, and classifies the outcome in its exit code: `0` clean · `1` pending · `20`
findings · `30` the review FAILED and must be re-requested · `40` the head moved under it · `70`
a gh/API failure (never silently "nothing waiting"). `scripts/review_preflight.sh` refuses the
easy setup mistakes first — detached HEAD, the primary checkout, `main`, a dirty tree, a branch
that does not contain `origin/main`, gh missing or unauthenticated.

These came **from blobly_net**, and `diff` against that copy is how you resync — but they are
**not identical any more**, so do not diff-and-overwrite. This repo's copy fixes four things net
has not got, each pinned by a fixture: a review body that names its sha by permalink instead of
the `Reviewed commit:` footer (`review_names_sha`), a clean verdict on the issues channel while
findings sit inline (`fresh_finding_count`, the false-clean guard), a single transient gh failure
killing an hour-long watch (`HARD_API_CODES`), and a discarded baseline sweep inside the request
lock. Carry a fix in whichever direction it is missing; never replace one file wholesale. The
`MartenH/blobly_net` slug inside the fixtures is inert stub data, not a cross-repo dependency.
The suite runs in CI — update it when the GitHub or Codex response shape changes. (Its case
count is deliberately not quoted here: a literal that every fixture invalidates is a doc that is
usually wrong, and a resync then looks like it gained or lost tests.)

The rules below are why the tool does what it does. Read them before changing it — each one is
a review that was lost.

- **`--paginate` everything**, but for two different reasons. Comments come back **ascending**,
  30 per page, so an un-paginated read drops the **newest** — the ones you are waiting for.
  `commits/<sha>/check-runs` is ordered by id **descending**, so there an un-paginated read keeps
  the newest page and drops **older** runs — a long-running job from an earlier workflow can be
  the one still pending. Either way the first page is not the answer. `--paginate` emits one
  page per line, so sum with `| awk '{s+=$1} END{print s+0}'` — not `bc` (absent in some agent
  environments), and not `--slurp` (gh refuses it alongside `--jq`). **Capture gh's exit status
  before the pipe**: on an auth or API failure gh returns 1 or 4 and prints nothing, `awk` then
  prints `0` and exits 0, and the result reads exactly like "nothing is waiting". Assign first,
  check `$?`, report the failure instead of a count. And `commits/<sha>/check-runs` pages are
  **objects**, not arrays — use `.check_runs | length` (or `.check_runs[]` to list); the array
  recipe would count an object's keys.
- **`gh api --jq` takes exactly one argument.** jq's own flags (`--arg`) make it exit 1 with no
  stdout, so the filter returns nothing and the channel looks empty. Interpolate instead.
- **Do NOT use the 👍 reaction as the verdict**, despite codex's footer saying "otherwise it
  will react with 👍". It cannot be made reliable: the reaction payload carries **no reviewed
  SHA**, so a fresh `+1` may belong to the previous head if the head moved while the review ran;
  and GitHub will not create a second identical reaction from the same actor, so on a later
  clean round the existing one keeps its ORIGINAL timestamp and no freshness test can ever pass.
  Both directions are broken, in opposite ways. Observed on net#84: the clean result arrived as
  a 👍 **and** as a comment naming the head, one second apart — the comment is the signal.
- **Flatten a comment body before matching it.** `Reviewed commit:` sits in the MIDDLE of a
  multi-line body, so piping it through `tail -1` matches against the footer and never fires.
  `gsub("\n";" ")` it into one line, id-prefixed, and take the highest id.
- **Never edit a watcher script while an instance is running.** bash reads a script
  incrementally, so the running copy executes half of the new file and dies on a comment.
  Write a new file instead.
- **Three channels**, and the first already contains the second:
  `pulls/N/comments` (source of truth — review-attached comments appear here too, so summing
  both double-counts) · `pulls/N/reviews/<id>/comments` (fallback; narrowing to the latest
  review hides earlier unhandled findings) · `issues/N/comments` (the verdict, or "Something
  went wrong" = the review FAILED and must be re-requested, not waited on).
- **Identify a result by head SHA prefix AND a freshness baseline.** Codex names a 10-char
  abbreviated SHA, so a 40-char compare never matches; but a retry after a failed review names
  the *same* SHA as the failure, so record the highest comment/review id first and require the
  match to beat it. Never match on wording.
- **A review body may omit `Reviewed commit:` entirely.** On #276 round 6 the body opened with
  a `/blob/<sha>` permalink and a P1 finding and carried no footer at all — so a watcher gated on
  the footer reported `pending` while five findings sat waiting. Accept EITHER the footer or a
  permalink naming the sha; both are sha-anchored, so neither matches a stale review. The
  **clean** path deliberately still requires the footer: loosening a "findings" match costs a
  wait, loosening a "clean" match merges unreviewed code.
- **A finding can live in the review BODY, not only inline.** Counting `pulls/N/comments` alone
  missed the round-6 P1 on service/version type coercion, because it was written into the review
  summary. Read both.
- **A force-push during a pending review gets you a verdict for the OLD commit.** Codex answers
  for the SHA it started on, so after an amend or rebase its "no major issues" names a commit
  that is no longer on the branch. Observed on emb#255: clean on `a1d3c667` while the head was
  `d052f77`. This is exactly why the verdict is matched by head SHA — re-request after any push
  rather than accepting it.
- **Test the watcher against a state whose answer you already know**, and print per-channel
  counts. These failures are invisible from the outside — a command that succeeds and returns
  nothing looks exactly like no news.
- Run it as a **tracked** background job, never a detached shell (`( ... & )`). A cron sweep
  over every open PR is the backstop for when the watcher itself is wrong.

### Answering a round

**React 👍/👎 on every finding, and reply in its thread.** Codex's footer asks "Useful? React
with 👍 / 👎", and that is the only channel the review has for learning what it got right;
leaving it empty tells it nothing, round after round. Note the two endpoints have different
shapes:

```sh
gh api -X POST repos/<o>/<r>/pulls/comments/<id>/reactions -f content='+1'   # or '-1'
gh api -X POST repos/<o>/<r>/pulls/<pr>/comments/<id>/replies -f body='…'
```

**A PR-level summary is not an answer.** On #276 rounds 1–4 were answered in-thread and rounds
5–6 were written up as one PR comment instead — ten findings left with no reply and no reaction,
which is what the maintainer sees on opening the PR (user: "You have 0 responses to codex").
Before calling a round handled, ask which findings nothing replies to:

```sh
scripts/codex_review_unanswered.sh <pr>     # exit 0 = every finding answered, 20 = some are not
```

That is a subcommand rather than a one-liner for two reasons, both of which bit the version of
this paragraph that shipped first: `--paginate` hands back **one array per page**, so a `--jq`
filter comparing findings against replies runs per page and calls a finding unanswered whenever
its reply landed on a later page — and the obvious `jq -s` repair needs a standalone `jq`, which
is **not installed in every agent environment** here (the same trap this file already records
for `bc`).

**What the reaction rates is whether the FINDING is true** — not whether you liked the remedy,
and not whether you are going to act on it here:

| the finding is… | react | and |
|---|---|---|
| a real defect you reproduced, or one plainly derivable from the code | 👍 | fix it |
| real, but **pre-existing** — not this PR's doing | 👍 | file an issue; say which, so it is not lost when the branch is |
| real, but the suggested **fix** is wrong or too narrow | 👍 | fix it your way and say why the shape differs |
| real, and caused by **your own previous round's fix** | 👍 | the strongest signal you get — go after the class, not the instance |
| a claim you **checked and it does not hold** | 👎 | one line of evidence; never a silent dismissal |
| an artifact of the review's own checkout (see the commit-identity note below) | 👎 | run that note's tests first |
| style with no defect behind it | 👎 | say so plainly |
| something you **cannot yet tell** | *wait* | investigate, then react — a reaction you have to take back is worse than a late one |

Then reply once at PR level with the round's disposition (finding · reaction · what happened),
**in addition to** the per-thread replies, so the maintainer can read it without opening each
one.

**When findings repeat in one path, write the test — do not stop the review.** A round count is
the wrong instrument: net#84's nine rounds were nine rounds of real findings. But when
consecutive rounds keep landing in the same uncovered place, the loop is designing an untested
path one repair at a time — cover it with a test, which ends the repeats at their source. When
instead a round restates rules another gate already owns, the answer is to share the rule, not
to copy it again (#276 rounds 4–6 → #277).

**This is the opposite direction from the reaction rule above.** WRITING a reaction is feedback
to codex and is expected of you. READING codex's 👍 as the verdict is what cannot be made to
work.

## Review guidelines

Enforce these as high-priority (P0/P1); they are the project's hard invariants.

> **Known non-finding — commit author identity.** Do not flag commits as authored by
> `codex@openai.com` (or any review-tool identity): that address appears only in review-side
> analysis checkouts, never in this repository's history. Commit identity is enforced
> authoritatively by CI (`.github/workflows/guard.yml` `commit-identity`, which runs on the
> real push and has rejected nothing that later landed) — a review claim that contradicts a
> green `commit-identity` check is an artifact, and it has been re-raised and re-refuted on
> eight PRs. Spend the finding budget on the code.

- **No runtime heap.** In `comm/`, `loom/`, and each example's runtime files
  (FBs, signals, generated): no `string`, no `map`, no growable `[]T`, no
  closures. Only fixed arrays (`[N]T`), value structs, static tables. An example's
  `main.v` (the thin entry — opens the socket, calls `gen.run`) is exempt
  (init-time, `string` ifname). The generated COM bus bridge lives in
  `gen/loom_gen.v` and **stays no-alloc** (channel + frames + value structs); it
  and `main.v` are the only example files that may `import driver`. `osal/` and
  `driver/` may allocate **only at init** (before the main loop), never in
  steady-state handlers. `tools/` is unrestricted. Flag any heap in a runtime layer.
  Examples build with **`-gc none`** (no collector — the runtime doesn't allocate);
  this also keeps the footprint small (no Boehm GC code/heap/threads linked).
  Exception (tier 1): a **bounded pool/arena carved from static memory** — fixed
  count, sized at config, provable ceiling, owned by one subsystem, exhaustion
  returns a value not a fault — is sanctioned for buffer-churn subsystems (net
  stack, etc.). That is NOT the heap (no `malloc`/fragmentation); the static
  worst-case footprint is preserved. See [docs/no-alloc.md](docs/no-alloc.md).
- **IOC is single-writer-per-channel (SPSC).** Each channel has exactly one
  producing partition. The lock-free algorithms are only
  valid under SPSC — flag any second writer, any second reader of a triple buffer, and any
  cross-core shared mutable state reached without the IOC.
  The PC runs the boards' cells: `osal/osal_cells.c` compiles `boards/common/iocb.c`, and the
  host's generated code calls the same `C.iocb_*` (`tools/loom2v/gen_cells.v`; which cells a node
  has: `tools/ecumodel/cells.v`, one per reading thread for a signal wider than a word). Never give
  the PC a signal path of its own; there is no `transport` key.
  The signals of ONE received CAN frame that a thread reads, two or more, are one value with one
  status and one lost count, on the PC, a board and between cores (`tools/loom2v/gen_frame.v`,
  REQ-PLACE-015; run on the PC by `testdata/frame_node`, whose `driver/can` is a script); any other
  signal crosses alone.
  The cell's size picks the form (`boards/common/ioc.h`, `IOC_WORD`): up to 4 bytes
  between threads of one core is one aligned word with a sticky published flag, no buffers and
  no interrupt mask; wider is the triple buffer. loom2v tells the pool which cells carry two
  words and refuses a publish a one-word cell would cut (`tools/loom2v/gen_ioc.v`). The pools and
  the FB, comm and eth thread stacks are sized to the node's signals (`tools/loom2v/gen_stack.v`).
- **Partition isolation.** `app/` must never import a driver; cross-core data
  flows only through the IOC (generated `C.iocb_*` / xioc calls). Flag direct cross-partition memory
  access — it breaks the memory-protection model.
- **No AUTOSAR vocabulary** in the developer-facing surface: **Loom** (not RTE),
  **handler** (not runnable), **Function Block / FB** for the application unit
  (not SWC, and not "component"/"software unit" — both overload the ISO 26262
  ladder; see docs/application-model.md). NOTE: config/code still use
  `[[component]]` pending the `component → fb` rename — that transitional state is
  expected, not a regression. Flag *adopting* an AUTOSAR term as one of our names
  (calling a thing RTE / runnable / SWC); merely *mentioning* such a term to
  explain why it's avoided is fine.
- **Generated code.** Each example's `gen/dbc_gen.v` (`dbc2cfg` — decode *and*
  encode), `gen/ecu_gen.v` (`cfg2v`), `sig/signals_gen.v` + `ports/ports_gen.v` +
  `gen/loom_gen.v` (`loom2v` — incl. the COM bus bridge + `run()`), and
  `signal-map.md` (`sigmap`) are produced by `make all` — never hand-edit them.
  Signal value types come from each `[[signal]].fields`; **external vs internal is
  explicit** — an endpoint that names a `[bus.*]` is external (the bridge
  rx-decodes / tx-encodes it via the DBC), else it's partition-to-partition.
  *Exception:* `examples/scale` is a **fully generated** benchmark — `tools/scale_gen`
  emits its `ecu.toml`, `bus.dbc`, `main.v` **and** `app/` FBs (200 of them can't be
  hand-written). So there, uniquely, `app/` is generated; nothing in `scale/` is
  committed except the `Makefile` (everything is materialized by `make all`).
- **Memory safety.** Scrutinize `unsafe` blocks, pointer casts, and that payloads
  fit their limit: 64 bytes, and `IOC_MAX` (1400) for a signal of a SOME/IP event.

## Conventions

- V, compiled via its C backend. Keep C interop in `osal/*_native.c` /
  `driver/can/*.c` behind the OSAL / driver-port boundary.
- Two backends only exist below the line: `osal/` and `driver/`. Everything above
  is platform-independent V and must stay that way.
