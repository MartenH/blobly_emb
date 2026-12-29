#!/usr/bin/env python3
"""h723_node's board image, run in QEMU and made to crash (docs/lifecycle.md "A crash") and to hang
(docs/watchdog.md): each time the node restarts by itself, and its start says where it crashed or hung.

    make BOARD=sim_m7 BUILD=build/sim all image && ./sim_crash_test.py

A debugger connection to QEMU stops the machine at a function, bends one register as a bug would,
and lets go. Then a handler's place is taken by code that misbehaves on purpose (boards/sim_m7/misdeeds.c):
handlers run without privileges (docs/memory-protection.md), so none of it may reach the platform's
memory or its registers. The image is the one sim_test.py runs. The ids are ecu.toml's and
gen/trace-manifest.csv's, the DID's layout ecu/crash.v's, written out here.
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../../../../boards/sim_m7"))
from sim_m7 import DACCVIOL, IACCVIOL, MSTKERR, PRECISERR, UNDEFINSTR, Crash, Misdeeds, Node  # noqa: E402

UDS_RX, UDS_TX, STEERING = 0x7C0, 0x7C8, 306
DID = b"\x01\x21"
DTC = b"\x06\x06\x00"
COMM, FRONT, IO = 1, 2, 3  # threads
LIMITER, MONITOR = 1, 2  # handlers
NOWHERE = 0x90000000  # no memory there
HARD_FAULT, HUNG, WATCHDOG, SVCALL = 3, 8, 9, 11  # boards/common/crash.h
THREAD_MS, COMM_MS, START_MS = 100, 1000, 1000  # the watchdog's limits, gen/loom_gen.v watch_limit and watch_start
FOR_EVER = 0xFFFFFFFF
UART0, AIRCR, MPU_CTRL = 0x40004000, 0xE000ED0C, 0xE000ED94
CLOCK, CLOCK_KHZ = 0x40028018, 25_000  # the counter board_now_us reads (mps2_an500.h SIM_COUNTER)
GAP = 128  # below application memory, tools/loom2v/gen_app.v app_mem_gap
# turns of a loop in misdeeds.c, each some 25 ms here, the tick being one: more than the comm thread's 10 ms,
# and less than the watchdog's 100 ms on a slower computer too
WORK_TURNS, STACK_TURNS = 1_250_000, 21_000_000


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


def uds(*req):
    return can.uds(bytes(req), UDS_RX, UDS_TX)


def crash_did():
    got = uds(0x22, *DID)
    assert got[:3] == b"\x62" + DID and len(got) == 3 + Crash.SIZE, got.hex(" ")
    return Crash(got[3:])


def dtc_status():
    """The crash DTC's status byte, once this start's test of it is through."""
    end = time.monotonic() + 10
    while True:
        got = uds(0x19, 0x0A)
        at = got.index(DTC)
        if not got[at + 3] & 0x40:  # testNotCompletedThisOperationCycle
            return got[at + 3]
        assert time.monotonic() < end, "the crash fault is never tested"


def snapshot():
    """The crash DID as the DTC's snapshot holds it."""
    got = uds(0x19, 0x04, *DTC, 0xFF)
    return Crash(got[got.index(DID) + 2:][:Crash.SIZE])


def crash(*steps):
    """Lets the node run to each function in turn, sets the registers given with it there, and waits
    until the application is back."""
    with node.debugger() as d:
        for at, regs in steps:
            d.run_to(node.symbol(at) & ~1)
            for r, v in regs.items():
                d.set_reg(r, v)
        d.run_to(node.symbol("crash_entry") & ~1)  # until then the comm thread may still run, and answer
        mark = can.caught_up()
    check(can.wait(lambda f: f.id == STEERING, since=mark), "restarts by itself")
    node.ran_well()


def misdeed(name, *args, watch=None, then="crash_entry"):
    """Has a misdeed run in the place of a handler, until the node reaches `then`. Returns how often the
    comm thread ran meanwhile."""
    kept, runs = misdeeds.run("app__SteerLimiter__on_50ms", name, *args, watch=watch, then=then,
                              interrupts="gen__g_comm_tcb")
    mark = can.mark()
    if watch:
        check(kept, "the memory there is as it was")
    check(can.wait(lambda f: f.id == STEERING, since=mark), "restarts by itself" if then == "crash_entry" else "goes on")
    node.ran_well()
    return runs


def refused(what, cfsr, address=None):
    c = crash_did()
    check((c.thread, c.handler, c.vector) == (FRONT, LIMITER, 0), f"names the thread and the handler ({c})")
    check(c.cfsr & cfsr and (address is None or c.address == address), what)


def misbehave():
    """Application code against everything docs/memory-protection.md says it cannot do."""
    area, area_end = node.symbol("__app_front_start__"), node.symbol("__app_front_end__")
    platform = node.symbol("g_life")
    code = node.symbol("app__SafetyMonitor__on_50ms") & ~3
    for what, at, cfsr in (("the platform's state", platform, DACCVIOL),
                           ("the first word past its own memory", area_end, DACCVIOL),
                           ("the word below it", area - 4, DACCVIOL),
                           ("the record of its own memory", node.symbol("gen__g_apparea_front"), DACCVIOL),
                           ("the platform's stack in its own thread", node.symbol("gen__g_front_stack") + 1024, DACCVIOL),
                           ("the program", code, DACCVIOL),
                           ("a peripheral", UART0, DACCVIOL),
                           ("the register that resets the chip", AIRCR, PRECISERR),
                           ("the register that turns the protection off", MPU_CTRL, PRECISERR)):
        print(f"application code writes {what}")
        misdeed("store", at, 0x05FA0004, watch=(at, 4))
        refused("refused, at that address", cfsr, at)

    print("it reads the platform's state")
    misdeed("load", platform)
    refused("refused, at that address", DACCVIOL, platform)

    print("it asks for privileges, for the interrupts to stop, and writes")
    misdeed("ask_for_privileges", platform, 1, watch=(platform, 4))
    refused("refused, at that address", DACCVIOL, platform)
    print("it only asks")
    misdeed("ask_for_privileges", 0, 0, then="app__SafetyMonitor__on_50ms")

    print("it makes a system call of its own")
    misdeed("stray_call")
    c = crash_did()
    check((c.thread, c.handler, c.exception, c.pc - 2) == (FRONT, LIMITER, SVCALL, misdeeds.at["stray_call"]),
          f"recorded as that ({c})")

    print("it calls itself until its stack is full")
    misdeed("recurse", 0, watch=(area - 256, 128))
    refused("refused at the end of its memory", DACCVIOL | MSTKERR)

    print("its stack pointer is in the comm thread's stack when an interrupt comes")
    sp = (node.symbol("gen__g_comm_stack") + 127 & ~127) + 512
    misdeed("lose_stack", sp, STACK_TURNS, watch=(sp - 256, 256))
    refused("the interrupt saves nothing there", MSTKERR)

    print("its stack is full but for the interrupt's 104 bytes when its thread is switched out")
    with node.debugger() as d:
        d.run_to(node.symbol("app__SteerLimiter__on_50ms") & ~1)
        d.write(area - GAP, b"\xa5" * GAP)
    runs = misdeed("lose_stack", area + 104, STACK_TURNS, watch=(area - GAP, GAP - 100),
                   then="app__SafetyMonitor__on_50ms")
    with node.debugger() as d:
        used = d.read(area - GAP, GAP)[GAP - 100:]
    check(runs > 0 and used != b"\xa5" * 100, f"{runs} times: the kernel's 100 bytes fit in the gap below its memory")

    print("it works for long, is interrupted and switched out")
    runs = misdeed("work", 0, WORK_TURNS, then="app__SafetyMonitor__on_50ms")
    check(runs > 0, f"{runs} times, and finds its registers as they were")
    runs = misdeed("work", platform, WORK_TURNS, watch=(platform, 4))
    check(runs > 0, f"{runs} times, and then writes the platform's state")
    refused("refused still, at that address", DACCVIOL, platform)

    print("it ends with every register spoiled")
    misdeed("spoil", then="app__SafetyMonitor__on_50ms")


def all_watched():
    """Waits until every thread has made a pass in this run: before its first one a thread has START_MS."""
    end = time.monotonic() + 10
    while True:
        with node.debugger() as d:
            threads = d.read(node.symbol("g_watch"), 16 * len((COMM, FRONT, IO)))  # struct watch_thread, watch.h
        if all(threads[at:at + 2] != b"\0\0" for at in range(4, len(threads), 16)):  # passes
            return
        check(time.monotonic() < end, "every thread makes a pass")
        time.sleep(0.02)


def hang(where, *steps, late, thread, limit=None, handler=0xFFFF, pc=None, vector=0, starting=False):
    """Hangs the node: each step is a function, and the registers set there, the last of which are what
    hangs it. Then holds the record to what was `late` (one of them, or several), what ran and how long it
    took to be found: from the hang, or from the kernel's start with `starting`. Returns how many SteeringAngle
    frames went out meanwhile, and in how many milliseconds of the comm thread's clock: a busy PC leaves some
    of the kernel's ticks out, and none of that clock."""
    print(where)
    all_watched()
    with node.debugger() as d:
        d.write(misdeeds.addr, misdeeds.code)
        for at, regs in steps:
            d.run_to(node.symbol(at) & ~1)
            for r, v in regs.items():
                d.set_reg(r, v)
        began, clock, mark = d.word(node.symbol("_tx_timer_system_clock")), d.word(CLOCK), can.caught_up()
        d.run_to(node.symbol("crash_entry") & ~1)
        took = d.word(node.symbol("_tx_timer_system_clock")) - (0 if starting else began)
        ms = (d.word(CLOCK) - clock & 0xFFFFFFFF) // CLOCK_KHZ
        end = can.caught_up()
        sent = sum(f.id == STEERING for f in can.frames[mark:end])
        mark = end
    check(can.wait(lambda f: f.id == STEERING, since=mark), "restarts by itself")
    node.ran_well()
    c = crash_did()
    if late:
        check(c.exception == HUNG and c.hfsr and not c.hfsr & ~sum(1 << t - 1 for t in late), f"says who was late ({c})")
    else:
        check(c.exception == WATCHDOG and c.hfsr == 0, f"says the hardware watchdog ended it ({c})")
    check((c.thread, c.handler, c.vector) == (thread, handler, vector), "and what ran")
    check(c.pc == 0 if pc is None else pc <= c.pc < pc + 16, "at which instruction" if pc else "nothing: it waited")
    if limit:
        check(limit - 20 <= took <= limit + 20, f"found after {took} ms")
    return sent, ms


def hangs():
    """What docs/watchdog.md says is found, and by whom: the tick, or the hardware watchdog."""
    spin, masked = misdeeds.at["spin"], misdeeds.at["spin_masked"]
    sleep = node.symbol("_tx_thread_sleep") & ~1
    front, limiter = "load_pub", "app__SteerLimiter__on_50ms"  # load_pub: front_thread at the end of a pass

    sent, ms = hang("a handler never ends", (limiter, {15: spin}), late=[FRONT], thread=FRONT, handler=LIMITER, pc=spin,
                    limit=THREAD_MS)
    check(sent <= ms // 50 + 1, f"its last SteeringAngle goes out {sent} times more in {ms} ms, and no longer than that")
    check(dtc_status() & 0x09 == 0x09, "the crash DTC failed, and confirmed")

    hang("its thread waits for something that never comes", (front, {0: FOR_EVER, 15: sleep}), late=[FRONT], thread=0,
         limit=THREAD_MS)
    hang("the comm thread waits for something that never comes", ("diag__next_frame", {0: FOR_EVER, 15: sleep}),
         late=[COMM], thread=0, limit=COMM_MS)
    hang("the comm thread never ends, above every other", ("diag__next_frame", {15: spin}), late=[FRONT, IO],
         thread=COMM, pc=spin, limit=THREAD_MS)
    hang("a handler never ends in its first call, after a crash", (limiter, {15: NOWHERE}),
         ("_tx_initialize_kernel_enter", {}), (limiter, {15: spin}), late=[FRONT], thread=FRONT, handler=LIMITER, pc=spin,
         limit=START_MS, starting=True)
    hang("the comm thread stops the interrupts, and never ends", ("diag__next_frame", {15: masked}), late=[],
         thread=COMM, pc=spin)
    hang("the CAN interrupt never ends", ("UARTRX0_IRQHandler", {15: spin}), late=[], thread=0,
         pc=spin, vector=16)


def cannot_start():
    """docs/bootloader.md "An application that cannot start": the boot manager holds it back."""
    limiter, kernel = "app__SteerLimiter__on_50ms", "_tx_initialize_kernel_enter"

    def fail(*steps):
        """Ends a run at each function in turn: the first one the run that goes on now, the others a start each."""
        with node.debugger() as d:
            d.write(misdeeds.addr, misdeeds.code)
            for at, pc in steps:
                d.run_to(node.symbol(at) & ~1)
                d.set_reg(15, pc)
                d.run_to(node.symbol("crash_entry") & ~1)
            return can.caught_up()

    def held_back(what):
        check(uds(0x22, 0xF1, 0x81) == b"\x62\xf1\x81\x02", what)

    print("an application that ran well crashes, two starts after it fail, and the third is good")
    mark = fail((limiter, NOWHERE), (limiter, NOWHERE), (kernel, NOWHERE))
    check(can.wait(lambda f: f.id == STEERING, since=mark), "it runs")
    began = time.monotonic()
    check(node.failed_starts() == 2, "two are counted")
    while node.failed_starts() is not None and time.monotonic() < began + 20:
        time.sleep(0.5)
    check(8 < time.monotonic() - began < 15, "and forgotten once it has run for 10 s")

    print("three fail: a crash, a hang, and a crash before the threads run")
    mark = fail((limiter, NOWHERE), (limiter, NOWHERE), (limiter, misdeeds.at["spin"]), (kernel, NOWHERE))
    held_back("the boot manager stays, and says that it holds back a valid application")
    check(uds(0x22, 0xF1, 0x95)[:3] == b"\x62\xf1\x95", "it names the image")
    node.pass_time(55)
    held_back("after 55 s still")
    check(uds(0x10, 0x03)[:2] == b"\x50\x03", "a tester opens a session")
    for _ in range(5):
        node.pass_time(4)
        check(uds(0x3E, 0x00) == b"\x7e\x00", "and keeps it open")
    held_back("a minute is over: the application is not tried meanwhile")
    check(not any(f.id == STEERING for f in can.frames[mark:]), "and has sent nothing")

    print("the tester closes it")
    can.send(UDS_RX, bytes([2, 0x10, 0x01]))
    mark = fail((kernel, NOWHERE))
    held_back("the application is tried, fails, and is held back again")
    check(node.failed_starts() == 4, "after four in a row")
    node.pass_time(61)
    check(can.wait(lambda f: f.id == STEERING, since=mark), "a minute later it is tried once more, and runs")
    c = crash_did()
    check(c.thread == 0 and c.count >= 2, f"it tells of the last crash, and that others came before it ({c})")
    check(uds(0x11, 0x01) == b"\x51\x01", "a tester resets it")
    mark = can.mark()
    check(can.wait(lambda f: f.id == STEERING, since=mark), "it runs again")
    check(node.failed_starts() == 4, "that was no failed start, and none is forgotten")
    node.ran_well()


def inside(pc, name):
    return 0 <= pc - (node.symbol(name) & ~1) < 0x400


with Node(os.path.join(HERE, "build/sim")) as node:
    misdeeds = Misdeeds(node)
    can = node.can
    can.cyclic(0x510, 0.5, lambda: bytes([0x10, 0x50]) + bytes(6))  # a peer keeps the network awake
    check(can.wait(lambda f: f.id == STEERING), "running")
    check(crash_did().raw == bytes(28), "no crash before this start: the DID is all zero")
    check(dtc_status() & 0x0F == 0, "and its DTC tested, passed")

    print("a handler writes through a wild pointer")
    crash(("app__SteerLimiter__on_50ms", {0: NOWHERE, 1: NOWHERE, 2: NOWHERE}))
    c = crash_did()
    check((c.core, c.cores, c.thread, c.handler) == (0, 1, FRONT, LIMITER), f"names the thread and the handler ({c})")
    check(inside(c.pc, "app__SteerLimiter__on_50ms"), "the instruction, inside that handler")
    check(c.address >> 16 == NOWHERE >> 16 and c.cfsr & DACCVIOL, "the address it tried to reach, and why")
    check((c.exception, c.vector, c.count) == (HARD_FAULT, 0, 1), "one crash, a HardFault, in no interrupt")
    check(dtc_status() & 0x09 == 0x09, "the DTC failed, and confirmed")
    check(snapshot().raw == c.raw, "with the record in its snapshot")

    print("another handler jumps to a wild address")
    crash(("app__SafetyMonitor__on_50ms", {15: NOWHERE}))
    c = crash_did()
    check((c.thread, c.handler, c.pc) == (FRONT, MONITOR, NOWHERE), f"names the thread, the handler and the address ({c})")
    check(c.cfsr & IACCVIOL and c.count == 1, "an instruction fetch, counted from one again")

    print("a handler returns through a wrong stack pointer")
    crash(("app__SteerLimiter__on_50ms", {13: 0x1FFFFFF0}))
    c = crash_did()
    check((c.thread, c.handler, c.pc) == (FRONT, LIMITER, 0), f"names the thread and the handler ({c})")

    print("a panic in the comm thread")
    crash(("diag__next_frame", {15: node.symbol("v_panic") & ~1}))
    c = crash_did()
    check((c.thread, c.handler) == (COMM, 0xFFFF), f"names the thread, which runs no handler ({c})")
    check(c.cfsr & UNDEFINSTR, "by the instruction a panic ends in")

    print("a handler writes over the program")
    code = node.symbol("app__SafetyMonitor__on_50ms") & ~0xFF
    crash(("app__SteerLimiter__on_50ms", {0: code, 1: code, 2: code}))
    c = crash_did()
    check((c.thread, c.handler) == (FRONT, LIMITER) and c.cfsr & DACCVIOL, f"names the thread and the handler ({c})")
    check(c.address >> 12 == code >> 12, "the address it tried to write")

    print("a handler follows a pointer nobody set")
    crash(("app__SteerLimiter__on_50ms", {0: 0, 1: 0, 2: 0}))
    c = crash_did()
    check((c.thread, c.handler) == (FRONT, LIMITER) and c.cfsr & DACCVIOL, f"names the thread and the handler ({c})")
    check(c.address < 0x100, "an address near 0")

    print("a handler jumps into data")
    data = node.symbol("gen__g_front_stack") & ~1
    crash(("app__SteerLimiter__on_50ms", {15: data}))
    c = crash_did()
    check((c.thread, c.handler, c.pc) == (FRONT, LIMITER, data), f"names the thread, the handler and the address ({c})")
    check(c.cfsr & IACCVIOL, "refused as an instruction fetch")

    print("a stack runs over: a handler's, the comm thread's, the interrupts'")
    for at, stack, where in (("app__SteerLimiter__on_50ms", "gen__g_appmem_front", (FRONT, LIMITER, 0)),
                             ("diag__next_frame", "gen__g_comm_stack", (COMM, 0xFFFF, 0)),
                             ("UARTRX0_IRQHandler", "__stack_start__", None)):
        end = node.symbol(stack)
        if stack != "gen__g_appmem_front":
            end = (end + 127 & ~127) + 128  # its guard's end. A handler's stack ends where its area does
        crash((at, {13: end}))
        c = crash_did()
        if where:
            check((c.thread, c.handler, c.vector) == where, f"names the thread and the handler ({c})")
        else:
            check(c.thread == 0 and c.vector >= 16, f"names the interrupt ({c})")
        check(c.cfsr & MSTKERR and c.pc == 0, "a stack with no room left, which is why no instruction is named")

    print("the CAN interrupt")
    crash(("UARTRX0_IRQHandler", {15: NOWHERE}))
    c = crash_did()
    check((c.thread, c.handler, c.vector >= 16) == (0, 0xFFFF, True), f"names the interrupt ({c})")

    print("a handler, and then the start after it, before the threads run")
    crash(("app__SteerLimiter__on_50ms", {15: NOWHERE}), ("_tx_initialize_kernel_enter", {15: NOWHERE}))
    c = crash_did()
    check((c.thread, c.count) == (0, 2), f"the last is told, and both are counted ({c})")

    misbehave()
    hangs()
    cannot_start()

    print("then a reset a tester asks for")
    time.sleep(1.5)  # [nvm] min_write_ms
    check(uds(0x11, 0x01) == b"\x51\x01", "0x11 01 answered")
    mark = can.mark()
    check(can.wait(lambda f: f.id == STEERING, since=mark), "running again")
    check(crash_did().raw == bytes(28), "no crash before this start")
    check(dtc_status() & 0x09 == 0x08, "the DTC passes, and stays confirmed")
    check(snapshot().count > 0, "its snapshot kept")
    check(uds(0x14, *DTC) == b"\x54" and DTC not in uds(0x19, 0x02, 0x08), "until a tester clears it")
print("h723_node crashing on the simulated board: all checks passed")
