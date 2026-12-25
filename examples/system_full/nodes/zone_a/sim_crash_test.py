#!/usr/bin/env python3
"""zone_a's board image, run in QEMU and made to crash (docs/lifecycle.md "A crash"): each time the
node restarts by itself, and its start says where it crashed.

    make BOARD=sim_m7 BUILD=build/sim all image && ./sim_crash_test.py

A debugger connection to QEMU stops the machine at a function, bends one register as a bug would,
and lets go. The image is the one sim_test.py runs. The ids are ecu.toml's and
gen/trace-manifest.csv's, the DID's layout ecu/crash.v's, written out here.
"""
import os
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../../../../boards/sim_m7"))
from sim_m7 import Node  # noqa: E402

UDS_RX, UDS_TX, STEERING = 0x7C0, 0x7C8, 306
DID = b"\x01\x21"
DTC = b"\x06\x06\x00"
COMM, FRONT = 1, 2  # threads
LIMITER, MONITOR = 1, 2  # handlers
NOWHERE = 0x90000000  # no memory there
HARD_FAULT = 3
PRECISERR, IBUSERR, UNDEFINSTR = 1 << 9, 1 << 8, 1 << 16  # CFSR
IACCVIOL, DACCVIOL, MSTKERR = 1 << 0, 1 << 1, 1 << 4  # CFSR, by the memory map


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


class Crash:
    def __init__(self, raw):
        (self.core, self.cores, self.thread, self.count, self.handler, self.exception, self.vector, self.pc,
         self.lr, self.address, self.cfsr, self.hfsr) = struct.unpack(">BBBBHBBIIIII", raw)
        self.raw = raw

    def __repr__(self):
        return " ".join(f"{k}={v:#x}" for k, v in vars(self).items() if k != "raw")


def uds(*req):
    return can.uds(bytes(req), UDS_RX, UDS_TX)


def crash_did():
    got = uds(0x22, *DID)
    assert got[:3] == b"\x62" + DID and len(got) == 3 + 28, got.hex(" ")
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
    return Crash(got[got.index(DID) + 2:][:28])


def crash(*steps):
    """Lets the node run to each function in turn, sets the registers given with it there, and waits
    until the application is back."""
    with node.debugger() as d:
        for at, regs in steps:
            d.run_to(node.symbol(at) & ~1)
            for r, v in regs.items():
                d.set_reg(r, v)
        mark = can.mark()
    check(can.wait(lambda f: f.id == STEERING, since=mark), "restarts by itself")


def inside(pc, name):
    return 0 <= pc - (node.symbol(name) & ~1) < 0x400


with Node(os.path.join(HERE, "build/sim")) as node:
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
    check(c.address >> 16 == NOWHERE >> 16 and c.cfsr & PRECISERR, "the address it tried to reach, and why")
    check((c.exception, c.vector, c.count) == (HARD_FAULT, 0, 1), "one crash, a HardFault, in no interrupt")
    check(dtc_status() & 0x09 == 0x09, "the DTC failed, and confirmed")
    check(snapshot().raw == c.raw, "with the record in its snapshot")

    print("another handler jumps to a wild address")
    crash(("app__SafetyMonitor__on_50ms", {15: NOWHERE}))
    c = crash_did()
    check((c.thread, c.handler, c.pc) == (FRONT, MONITOR, NOWHERE), f"names the thread, the handler and the address ({c})")
    check(c.cfsr & IBUSERR and c.count == 1, "an instruction fetch, counted from one again")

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
    for at, stack, where in (("app__SteerLimiter__on_50ms", "gen__g_front_stack", (FRONT, LIMITER, 0)),
                             ("diag__next_frame", "gen__g_comm_stack", (COMM, 0xFFFF, 0)),
                             ("UARTRX0_IRQHandler", "__stack_start__", None)):
        guard = (node.symbol(stack) + 127) & ~127
        crash((at, {13: guard + 128}))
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

    print("then a reset a tester asks for")
    time.sleep(1.5)  # [nvm] min_write_ms
    check(uds(0x11, 0x01) == b"\x51\x01", "0x11 01 answered")
    mark = can.mark()
    check(can.wait(lambda f: f.id == STEERING, since=mark), "running again")
    check(crash_did().raw == bytes(28), "no crash before this start")
    check(dtc_status() & 0x09 == 0x08, "the DTC passes, and stays confirmed")
    check(snapshot().count > 0, "its snapshot kept")
    check(uds(0x14, *DTC) == b"\x54" and DTC not in uds(0x19, 0x02, 0x08), "until a tester clears it")
print("zone_a crashing on the simulated board: all checks passed")
