#!/usr/bin/env python3
"""Four threads with application code of their own: one FB interrupts the other inside its handler, and two
services pass blocks through a pool
(scripts/app_threads_check.sh, which builds the node this runs).

    scripts/app_threads/check.py <the node's build/sim>
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../boards/sim_m7"))
from sim_m7 import DACCVIOL, UNDEFINSTR, Crash, Misdeeds, Node  # noqa: E402

UDS_RX, UDS_TX, FROM_FRONT, FROM_BACK = 0x7C0, 0x7C8, 306, 308
FRONT, BACK, PACKER, CHECKER = (3, 0), (2, 1), (4, 2), (5, 3)  # thread and handler, gen/trace-manifest.csv
ON_FRONT, ON_BACK = "gen__app_front_thread_front_on_50ms", "gen__app_back_thread_back_on_5ms"
ON_PACKER, ON_CHECKER = "gen__app_pack_thread_packer_on_wake", "gen__app_check_thread_checker_on_wake"
PACKERS, CHECKERS = 1 << 8, 2 << 8  # their ends of the pool, as a service asks for them (comm/bulk/handles.v)
LOAN, WRITE, TAKE, READ = 0, 1, 5, 6
BAD = 360  # what Front sends once a block was not the next one, whole
# of a misdeed's loop: some 30 ms, where Back's thread runs every one, and less than the watchdog's 100 ms on a
# slower computer too
TURNS = 1_000_000


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


def runs_on():
    mark = can.mark()
    return all(can.wait(lambda f: f.id == id, since=mark) for id in (FROM_FRONT, FROM_BACK))


def refused(who, address):
    check(runs_on(), "restarts by itself")
    node.ran_well()
    got = can.uds(b"\x22\x01\x21", UDS_RX, UDS_TX)
    c = Crash(got[3:])
    check((c.thread, c.handler) == who and c.cfsr & DACCVIOL and c.address == address,
          f"refused, at that address ({c})")


def blocks_pass():
    """Front sends in how many of its runs more blocks had come, modulo 360: it has to go on, and never say BAD"""
    seen = []
    for _ in range(10):
        mark = can.mark()
        f = can.wait(lambda f: f.id == FROM_FRONT, since=mark)
        seen.append(int.from_bytes(f.data[:4], "little") if f else None)
    ok = None not in seen and BAD not in seen and len(set(seen)) > 5
    if not ok:
        print(f"Front sent {seen}", flush=True)
    return ok


def refused_end(who):
    check(runs_on(), "restarts by itself")
    node.ran_well()
    c = Crash(can.uds(b"\x22\x01\x21", UDS_RX, UDS_TX)[3:])
    check((c.thread, c.handler) == who and c.cfsr & UNDEFINSTR and c.pc & ~1 == node.symbol("app_refuse") & ~1,
          f"refused ({c})")


with Node(sys.argv[1]) as node:
    can = node.can
    can.cyclic(0x510, 0.5, lambda: bytes([0x10, 0x50]) + bytes(6))  # a peer keeps the network awake
    misdeeds = Misdeeds(node)
    front, back = (node.symbol(f"gen__g_appmem_{t}_thread") for t in ("front", "back"))
    check(runs_on(), "both FBs' handlers run")
    check(blocks_pass(), "and the services pass blocks, each whole and in order")

    ps = can.shell("ps", (0x7F4, 0x7F5, 0x7F6))
    app = {r.split()[0]: r.split()[5:] for r in ps.splitlines() if r}  # after name, pri, state, stack, cpu
    used = {t: app[f"{t}_thread"][0].split("/") for t in ("front", "back", "pack", "check")}
    check([size for _, size in used.values()] == ["1024", "768", "1536", "4096"]
          and all(0 < int(u) < 512 for u, _ in used.values())
          and app["comm"] == [], f"the shell says what was used of their stacks, and no other thread has one: {used}")

    print("Back interrupts Front inside its handler")
    _, runs = misdeeds.run(ON_FRONT, "work", 0, TURNS, then=ON_FRONT,
                           interrupts="gen__g_back_thread_tcb")
    check(runs > 1 and runs_on(), f"{runs} times: Front finds its registers as they were, and both go on")
    check(blocks_pass(), "as the services do")

    print("then Front writes to Back's memory")
    same, runs = misdeeds.run(ON_FRONT, "work", back, TURNS, watch=(back, 4), interrupts="gen__g_back_thread_tcb")
    check(runs > 1 and same, f"after {runs} interruptions, and the memory there is as it was")
    refused(FRONT, back)

    print("Front reads Back's memory")
    misdeeds.run(ON_FRONT, "load", back)
    refused(FRONT, back)

    print("Back writes to Front's memory")
    same, _ = misdeeds.run(ON_BACK, "store", front, 1, watch=(front, 4))
    check(same, "the memory there is as it was")
    refused(BACK, front)

    # a service asks the platform for its pool ends, and names the memory a block is copied from or to
    platform = node.symbol("gen__g_st_pack_thread")  # where the platform keeps Packer's end
    print("Packer has the platform copy the platform's own memory into its buffer")
    misdeeds.run(ON_PACKER, "app_sys", PACKERS | WRITE, 0, platform, 16, first=(PACKERS | LOAN, 0, 0, 0))
    refused(PACKER, platform)

    print("Checker has it copy a block over Front's memory")
    same, _ = misdeeds.run(ON_CHECKER, "app_sys", CHECKERS | READ, 0, front, 16, watch=(front, 16),
                           first=(CHECKERS | TAKE, 0, 0, 0))
    check(same, "the memory there is as it was")
    refused(CHECKER, front)

    for who, on, end, what in ((PACKER, ON_PACKER, CHECKERS | TAKE, "Checker's end"),
                               (CHECKER, ON_CHECKER, CHECKERS | LOAN, "a buffer to fill, from the end that empties them"),
                               (FRONT, ON_FRONT, PACKERS | LOAN, "Packer's end, being no service"),
                               (PACKER, ON_PACKER, 3 << 8, "an end there is none of")):
        print(f"{'Front' if who == FRONT else 'Packer' if who == PACKER else 'Checker'} asks for {what}")
        misdeeds.run(on, "app_sys", end, 0, 0, 0)
        refused_end(who)
    check(blocks_pass(), "after all of which the services pass blocks")
print("four threads with application code of their own: all checks passed")
