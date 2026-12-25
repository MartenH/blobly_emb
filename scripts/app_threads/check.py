#!/usr/bin/env python3
"""Two threads with application code of their own, one interrupting the other inside its handler
(scripts/app_threads_check.sh, which builds the node this runs).

    scripts/app_threads/check.py <the node's build/sim>
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../boards/sim_m7"))
from sim_m7 import DACCVIOL, Crash, Misdeeds, Node  # noqa: E402

UDS_RX, UDS_TX, FROM_FRONT, FROM_BACK = 0x7C0, 0x7C8, 306, 308
FRONT, BACK = (3, 0), (2, 1)  # thread and handler, gen/trace-manifest.csv
ON_FRONT, ON_BACK = "gen__app_front_thread_front_on_50ms", "gen__app_back_thread_back_on_5ms"
TURNS = 3_000_000  # of a misdeed's loop: some tens of milliseconds, where Back runs every 5


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


def runs_on():
    mark = can.mark()
    return all(can.wait(lambda f: f.id == id, since=mark) for id in (FROM_FRONT, FROM_BACK))


def refused(who, address):
    check(runs_on(), "restarts by itself")
    got = can.uds(b"\x22\x01\x21", UDS_RX, UDS_TX)
    c = Crash(got[3:])
    check((c.thread, c.handler) == who and c.cfsr & DACCVIOL and c.address == address,
          f"refused, at that address ({c})")


with Node(sys.argv[1]) as node:
    can = node.can
    can.cyclic(0x510, 0.5, lambda: bytes([0x10, 0x50]) + bytes(6))  # a peer keeps the network awake
    misdeeds = Misdeeds(node)
    front, back = (node.symbol(f"gen__g_appmem_{t}_thread") for t in ("front", "back"))
    check(runs_on(), "both threads' handlers run")

    ps = can.shell("ps", (0x7F4, 0x7F5, 0x7F6))
    app = {r.split()[0]: r.split()[5:] for r in ps.splitlines() if r}  # after name, pri, state, stack, cpu
    used = {t: app[f"{t}_thread"][0].split("/") for t in ("front", "back")}
    check([size for _, size in used.values()] == ["1024", "768"] and all(0 < int(u) < 512 for u, _ in used.values())
          and app["comm"] == [], f"the shell says what was used of their stacks, and no other thread has one: {used}")

    print("Back interrupts Front inside its handler")
    _, runs = misdeeds.run(ON_FRONT, "work", 0, TURNS, then=ON_FRONT,
                           interrupts="gen__g_back_thread_tcb")
    check(runs > 1 and runs_on(), f"{runs} times: Front finds its registers as they were, and both go on")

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
print("two threads with application code of their own: all checks passed")
