#!/usr/bin/env python3
"""The H755's helper core inside its fence (scripts/fence_check.sh, which builds the image this runs).

    scripts/fence/check.py <h755_node_m4's build> <the xcore_gen.h it was built with>

There is no Cortex-M7 beside it: this script writes what the owner would into its half of the shared
memory (boards/common/xcore_map.h), and reads the other half.
"""
import os
import re
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../boards/sim_m7"))
from sim_m7 import DACCVIOL, Misdeeds, Node  # noqa: E402

CODE, CODE_END = 0x00100000, 0x001C0000
RAM_END = 0x20040000
OWNER, SAT = 0x21000000, 0x21008000  # the shared memory's halves
CLK, REQ, CRASH, OW_ACK = OWNER + 0x8, OWNER + 0x10, OWNER + 0xF40, OWNER + 0x1000
LAYOUT_ACK, EPOCH, BUSY = SAT + 0x14, SAT + 0x18, SAT + 0xC24
RCC_C2, ART, HSEM = 0x21100000, 0x21100010, 0x21100100
UART0 = 0x40004000  # a peripheral the image has no business with
CLOCKS_READY, CRASHED = 0x434C4B52, 0x43524153  # xcore_map.h, crash.h
ON = "gen__app_model_sat_load_a_on_10ms"


class Core(Node):
    """The image alone on a Cortex-M4 (QEMU's mps2-an386, which has 8 MPU regions)."""

    def __init__(self, build):
        super().__init__(build, buses=0)
        self.name = "h755_node_m4"

    def __enter__(self):
        self._dir = tempfile.TemporaryDirectory(prefix="fence.")
        self._gdb = os.path.join(self._dir.name, "gdb")
        # its flash: the image, the rest erased
        with open(os.path.join(self.build, f"{self.name}.bin"), "rb") as f:
            flash = f.read().ljust(CODE_END - CODE, b"\xff")
        image = os.path.join(self._dir.name, "flash.img")
        with open(image, "wb") as f:
            f.write(flash)
        self._qemu = subprocess.Popen(
            ["qemu-system-arm", "-M", "mps2-an386", "-display", "none", "-monitor", "none", "-serial", "null",
             "-global", f"armv7m.init-nsvtor={CODE:#x}",
             "-device", f"loader,file={image},addr={CODE:#x},force-raw=on",
             "-gdb", f"unix:{self._gdb},server=on,wait=off"], stdin=subprocess.DEVNULL)
        for _ in range(200):
            if os.path.exists(self._gdb):
                return self
            time.sleep(0.05)
        self.__exit__()
        raise AssertionError("QEMU does not start")


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


def words(at, n=1):
    with core.debugger() as d:
        return struct.unpack(f"<{n}I", d.read(at, 4 * n))


def word(at):
    return words(at)[0]


def until(cond, timeout=20.0):
    end = time.monotonic() + timeout
    while not cond():
        if time.monotonic() > end:
            return False
        time.sleep(0.1)
    return True


def release():
    """As the owner does at each of its starts: a new identity, its half made, then the clocks ready"""
    global boot
    boot += 2
    with core.debugger() as d:
        d.write(CLK, bytes(8))
        d.write(OW_ACK, struct.pack("<II", boot ^ LAYOUT, boot))
        d.write(REQ, struct.pack("<I", boot))
        d.write(CLK + 4, struct.pack("<I", boot))
        d.write(CLK, struct.pack("<I", CLOCKS_READY))


def works():
    """It answers the owner's handshake, and goes on publishing how busy it is, with a count"""
    if not until(lambda: word(LAYOUT_ACK) == boot ^ LAYOUT):
        return False
    was = word(BUSY)
    return until(lambda: word(BUSY) != was)


def refused(what, name, *args):
    print(what)
    at = args[0]
    epoch = word(EPOCH)
    kept, _ = misdeeds.run(ON, name, *args, watch=(at, 4))
    check(kept, "the memory there is as it was")
    check(until(lambda: word(CRASH) == CRASHED), "a crash is recorded, outside the fence")
    got = dict(zip(FIELDS, words(CRASH, len(FIELDS))))
    check(got["CFSR"] & 0xFF & DACCVIOL and got["ADDRESS"] == at,
          f"refused by the memory map, at that address (pc={got['PC']:#x} address={got['ADDRESS']:#x} cfsr={got['CFSR']:#x})")
    with core.debugger() as d:
        d.write(CRASH, bytes(4))
    release()
    check(works() and word(EPOCH) == epoch + 1, "it started again, and works")


def allowed(what, name, *args):
    misdeeds.run(ON, name, *args, then=ON)
    check(works() and word(CRASH) != CRASHED, what)


with open(sys.argv[2]) as f:
    LAYOUT = int(re.search(r"XCORE_LAYOUT_ID (0x[0-9a-f]+)u", f.read())[1], 16)
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../boards/common/crash.h")) as f:
    FIELDS = re.findall(r"^\tCRASH_W_(\w+)", f.read(), re.M)
boot = 0x1001
with Core(sys.argv[1]) as core:
    misdeeds = Misdeeds(core, CODE_END - 0x1000)
    release()
    check(works(), "the helper core runs inside its fence")
    check(until(lambda: word(core.symbol("g_bulk_tx_full")) > 0) and word(core.symbol("g_doorbell_rung")) > 0,
          "it has filled the buffer pool and rung the doorbell")
    check(word(RCC_C2) == 1 << 14 and word(ART) == 1 | (CODE >> 12 & 0xFFF00),
          "it had switched the cache of its flash on before the fence closed those registers")
    allowed("it reads the owner's half of the shared memory", "load", REQ)
    allowed("it writes its own half", "store", SAT + 0xFF0, 1)
    allowed("it reaches the semaphore", "store", HSEM, 0)

    refused("it writes the owner's half", "store", REQ, 1)
    refused("it writes its own program", "store", CODE, 1)
    refused("it reads the parameter journal", "load", CODE_END)
    refused("it reads the other core's program", "load", CODE - 4)
    refused("it reads the other core's RAM", "load", RAM_END)
    refused("it reads address 0", "load", 0)
    refused("it writes a peripheral", "store", UART0, 1)
    refused("it writes the clocks it could reach before the fence", "store", RCC_C2, 0)
print("the helper core inside its fence: all checks passed")
