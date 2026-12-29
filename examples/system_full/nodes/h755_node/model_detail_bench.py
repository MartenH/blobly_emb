#!/usr/bin/env python3
"""ModelDetail on the bench (docs/service-threads.md): bench_test.sh runs this against the running
image, over SWD alone, once after a boot and once after a reset.

  1. The doorbell wakes the service: it runs again within milliseconds, where a service whose data
     comes from another core looks for itself only every 100 ms ("Waking").
  2. Every block is whole, and none is missing while nobody reads the board. A read stops the CM7 and
     not the CM4, which then drops what finds every buffer in use, so the service counts the blocks
     since the last missing one: 5 s after a read that is most of 5 s of them.
  3. MainLoadA, an FB above it, keeps its 10 ms, but for PowertrainCtrl, which its thread runs first each
     50 ms and which takes 1.6 ms; the service's stack has room.

A read stops the CM7's cycle counter with it, so nothing here measures time on this PC across one: the
image's own trace ring (boards/common/trace_hooks.c) and counters are the evidence.

Usage: model_detail_bench.py <ST-LINK serial>
Needs st-flash, arm-none-eabi-nm, gdb-multiarch. Exit: 0 pass, 1 a check or the tooling failed.
"""
import csv
import os
import re
import subprocess
import sys
import tempfile
import time

ELF, MANIFEST = "build/h755_node.elf", "gen/trace-manifest.csv"
RING, REC = 256, 8  # trace_hooks.c RING_CAP and a record's bytes
FB = 2  # a record's kind
FILL = 0xEF  # ThreadX fills a new thread's stack with it
QUIET = 5  # seconds nobody reads the board
SOON = 50_000  # us: well under the 100 ms look, and over what the FBs above can hold it off
LATE = 2_000  # us: PowertrainCtrl's 1.6 ms on the same thread, and what interrupts add
FIELDS = ("good", "bad", "missing", "in_row", "last")


def stop(text):
    print(f"  FAIL: {text}", flush=True)
    raise SystemExit(1)


def run(*cmd):
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    except OSError as e:
        stop(e)
    if r.returncode:
        stop(f"{cmd[0]}:\n" + (r.stdout + r.stderr)[-2000:])
    return r.stdout


def read(addr, size):
    lo = addr & ~3  # st-flash reads whole words
    whole = (addr + size - lo + 3) & ~3
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "ram")
        run("st-flash", "--serial", serial, "read", out, hex(lo), str(whole))
        got = b""
        if os.path.exists(out):
            with open(out, "rb") as f:
                got = f.read()
    if len(got) != whole:  # st-flash can report success and write nothing: never read that as 0
        stop(f"an SWD read of {whole} bytes at {lo:#x} gave {len(got)}")
    return got[addr - lo:][:size]


def state():
    """ModelDetail's counters, all from one read. Their places come from the ELF's debug information."""
    show = [a for f in FIELDS for a in ("-ex", f"output (unsigned long)&gen__g_appmem_detail.model_detail.{f}",
                                        "-ex", "echo \\n")]
    at = [int(a) for a in re.findall(r"^(\d+)$", run("gdb-multiarch", "-nx", "-batch", *show, ELF), re.M)]
    if len(at) != len(FIELDS):
        stop("gdb-multiarch does not find ModelDetail's counters")
    base = min(at)
    ram = read(base, max(at) + 4 - base)
    return {f: int.from_bytes(ram[a - base:][:4], "little") for f, a in zip(FIELDS, at)}


def starts_apart(handlers):
    """One look at the trace ring: per handler, the us between the starts of its runs."""
    at, ring = syms["g_head"][0], syms["g_ring"][0]
    lo = min(at, ring)
    ram = read(lo, max(at + 4, ring + RING * REC) - lo)
    head = int.from_bytes(ram[at - lo:][:4], "little")
    recs = [ram[ring - lo + i:][:REC] for i in range(0, RING * REC, REC)]
    recs = recs[head % RING:] + recs[:head % RING] if head >= RING else recs[:head]
    out = []
    for h in handlers:
        starts = [int.from_bytes(r[3:6], "little") for r in recs
                  if int.from_bytes(r[:2], "little") == FB << 14 | ids[h]]
        out.append([(b - a) % (1 << 24) for a, b in zip(starts, starts[1:])])
    return out


def check(cond, what):
    global failed
    print(("  ok: " if cond else "  FAIL: ") + what, flush=True)
    failed |= not cond


if len(sys.argv) != 2:
    raise SystemExit(__doc__)
serial, failed = sys.argv[1], False
os.chdir(os.path.dirname(os.path.abspath(__file__)))
syms = {n: (int(a, 16), int(size, 16)) for a, size, n in
        re.findall(r"^(\S+) (\S+) \w (\S+)$", run("arm-none-eabi-nm", "-S", ELF), re.M)}
with open(MANIFEST) as f:
    ids = {r[3]: int(r[0]) for r in csv.reader(f) if len(r) == 7 and r[0].isdigit()}

before = state()["last"]
time.sleep(QUIET)
s = state()
sent = (s["last"] - before) % (1 << 32)
check(s["good"] > 0 and s["bad"] == 0, f"ModelDetail: {s['good']} blocks whole, {s['bad']} not")
check(sent > 100 * QUIET, f"the CM4 filled {sent} in about {QUIET} s")
check(s["in_row"] > sent // 2, f"the last {s['in_row']} came without a missing one ({s['missing']} missing in all)")

woken, load = [], []
for _ in range(12):
    a, b = starts_apart(["ModelDetail", "MainLoadA"])
    woken, load = woken + a, load + b
check(woken and max(woken) < SOON, f"it runs {min(woken, default=0)} to {max(woken, default=0)} us apart in "
      f"{len(woken)} intervals (want under {SOON})")
check(load and max(abs(g - 10_000) for g in load) <= LATE, f"MainLoadA runs {min(load, default=0)} to "
      f"{max(load, default=0)} us apart in {len(load)} intervals (want 10000, within {LATE})")

addr, size = syms["gen__g_detail_stack"]
ram = read(addr, size)
used = size - next((i for i, b in enumerate(ram) if b != FILL), size)
check(0 < used <= size * 9 // 10, f"its stack: {used} of {size} bytes used, at most")
raise SystemExit(failed)
