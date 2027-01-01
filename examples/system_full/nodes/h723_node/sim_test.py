#!/usr/bin/env python3
"""h723_node's board image, run in QEMU (docs/simulated-board.md): its generated communication thread, its
FBs' thread, its diagnostics, its fault memory and its boot manager, with a tester's frames going in.

    make BOARD=sim_m7 BUILD=build/sim all image && ./sim_test.py

The ids and layouts are canfd_net.dbc's and ecu.toml's, written out here so the test does not lean on the
code it checks. Every wait is for a frame, with a bound far above what the node needs.
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../../../../boards/sim_m7"))
from sim_m7 import Frame, Node  # noqa: E402

UDS_RX, UDS_TX = 0x7C0, 0x7C8
ALIVE, POWER_MODE = 0x513, 0x112
SPEED, HEADLIGHT, SAFETY, STEERING, SAFETY_VIEW, LAMP = 304, 305, 296, 306, 308, 309
OK, TIMEOUT, INTEGRITY = 1, 2, 3  # sig.RxStatus
NOT_NOW = b"\x7f\x10\x22"  # conditionsNotCorrect


def u32(v):
    return v.to_bytes(4, "little") + bytes(4)


def val(f):
    return int.from_bytes(f.data[:4], "little")


def p01_crc(data, data_id, crc_at):
    """AUTOSAR E2E Profile 1: CRC-8 poly 0x1D, start 0, over the Data ID and every byte but the CRC's."""
    crc = 0
    for b in [data_id & 0xFF, data_id >> 8] + [b for i, b in enumerate(data) if i != crc_at]:
        crc ^= b
        for _ in range(8):
            crc = (crc << 1 ^ 0x1D) & 0xFF if crc & 0x80 else crc << 1
    return crc


class SafetyCmd:
    def __init__(self, level):
        self.level, self.counter, self.corrupt = level, 0, False

    def __call__(self):
        d = bytearray(8)
        d[0:2] = self.level.to_bytes(2, "little")
        d[3] = self.counter
        self.counter = (self.counter + 1) % 15
        d[2] = p01_crc(d, 85, 2) ^ (0xFF if self.corrupt else 0)
        return bytes(d)


def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what, flush=True)
    if not cond:
        raise SystemExit(1)


def uds(can, *req):
    return can.uds(bytes(req), UDS_RX, UDS_TX)


def view(status, level):
    """SafetyView as SafetyMonitor makes it: the receive status, frames lost, the level it trusts."""
    return lambda f: f.id == SAFETY_VIEW and val(f) & 0xFF == status and val(f) >> 16 == level


def mode(m):
    """PowerModeE: the mode, no reasons (docs/vehicle-power.md)."""
    return m.to_bytes(4, "little")


with Node(os.path.join(HERE, "build/sim")) as node:
    can = node.can
    check(can.wait(lambda f: True, 1.5) is None, "silent while the network sleeps")

    # a peer that asks for the network, for the whole test
    can.cyclic(0x510, 0.5, lambda: bytes([0x10, 0x50]) + bytes(6))
    check(can.wait(lambda f: f.id == ALIVE and f.data[0] == 0x13, since=0), "its alive frame once a peer asks")

    # received signals -> FB -> sent signals
    can.cyclic(SPEED, 0.1, lambda: u32(50))
    check(can.wait(lambda f: f.id == STEERING and val(f) > 340), "steering unlimited at 50 km/h")
    can.cyclic(SPEED, 0.1, lambda: u32(120))
    # SteerSensor sweeps 0..355 in 5s, 72 steps of 50 ms: a whole sweep, limited
    check(can.wait(lambda f: f.id == STEERING and val(f) == 180), "steering limited to 180 at 120 km/h")
    at = can.mark()
    can.wait(lambda f: False, 4.0)
    sent = [val(f) for f in can.frames[at:] if f.id == STEERING]
    # the sweep began again in it: one of its first steps was sent. Not 0 itself, since a step lasts as
    # long as the sending cycle, and on a loaded PC one can pass between two frames.
    check(max(sent) == 180 and min(sent) < 30, f"and never past it in a whole sweep ({min(sent)}..{max(sent)})")
    f = can.wait(lambda f: f.id == STEERING)
    check(f.fd and not f.ext, "as an 11-bit CAN-FD frame")
    check(40 <= len(sent) <= 90, f"SteeringAngle on its 50 ms cycle ({len(sent)} in 4 s)")
    can.cyclic(HEADLIGHT, 0.1, lambda: u32(1))
    check(can.wait(lambda f: f.id == LAMP and val(f) == 1), "headlight on by its command")
    can.cyclic(HEADLIGHT, 0.1, lambda: u32(0))
    check(can.wait(lambda f: f.id == LAMP and val(f) == 0), "and off again")

    # a protected frame: its status reaches the FB
    cmd = SafetyCmd(500)
    can.cyclic(SAFETY, 0.05, cmd)
    check(can.wait(view(OK, 500)), "a protected command: ok, its level used")
    cmd.corrupt = True
    check(can.wait(view(INTEGRITY, 0)), "a wrong CRC: integrity, the level withheld")
    cmd.corrupt = False
    check(can.wait(view(OK, 500)), "ok again")
    can.cyclic(SAFETY, 0.05, None)
    check(can.wait(view(TIMEOUT, 0)), "the sender silent: timeout")

    # diagnostics
    check(uds(can, 0x22, 0xF1, 0x90) == b"\x62\xf1\x90BLOBLY-ZONE_A-H723", "0x22 F190")
    at = can.mark()
    many = uds(can, 0x22, *[0xF1, 0x90] * 8)
    check(many == b"\x62" + b"\xf1\x90BLOBLY-ZONE_A-H723" * 8, "eight DIDs in one answer")
    kinds = [f.data[0] >> 4 for f in can.frames[at:] if f.id == UDS_TX]
    check(kinds == [1, 2, 2], f"in a First Frame and two Consecutive Frames ({kinds})")
    # a frame cut short, as a reset cuts one, claiming more bytes than the two whole frames behind it
    at = can.mark()
    can.send_bytes(Frame(0x123, bytes(32), fd=True).encode()[:8] +
                   Frame(HEADLIGHT, u32(0)).encode() + Frame(UDS_RX, b"\x02\x3e\x00".ljust(8, b"\0")).encode())
    check(can.wait(lambda f: f.id == UDS_TX and f.data[1:3] == b"\x7e\x00", since=at), "both frames behind a cut one received")
    check(uds(can, 0x2E, 0x01, 0x10, 0x68, 0x01)[:2] == b"\x7f\x2e", "a parameter write refused while locked")

    # a fault: set by the FB, stored in the flash journal, still there after a reset
    can.cyclic(SPEED, 0.1, lambda: u32(300))
    dtc = b"\xc4\x01\x00"
    end = time.monotonic() + 10
    while dtc not in uds(can, 0x19, 0x02, 0x08) and time.monotonic() < end:
        time.sleep(0.05)
    check(dtc in uds(can, 0x19, 0x02, 0x08), "an implausible speed confirms its DTC")
    can.cyclic(SPEED, 0.1, lambda: u32(50))
    time.sleep(1.5)  # [nvm] min_write_ms
    check(uds(can, 0x11, 0x01) == b"\x51\x01", "0x11 01 answered")
    at = can.mark()
    check(can.wait(lambda f: f.id == STEERING, since=at), "running again after the reset")
    check(dtc in uds(can, 0x19, 0x02, 0x08), "the DTC survived it, in the journal")

    # the hand-over to the boot manager: not while the car is in use, nor once the power master falls silent
    # then. The node requests the network in those modes, so its alive frame says when it has heard one
    # (before the session is open: that requests it too).
    can.cyclic(POWER_MODE, 0.1, lambda: mode(2))
    check(can.wait(lambda f: f.id == ALIVE and f.data[1] & 0x08 == 0), "the network requested in Comfort")
    check(uds(can, 0x10, 0x03)[:2] == b"\x50\x03", "extended session")
    check(uds(can, 0x10, 0x02) == NOT_NOW, "no programming session in Comfort")
    for name, m in ("Ignition", 3), ("Driving", 4):
        can.cyclic(POWER_MODE, 0.1, lambda m=m: mode(m))
        time.sleep(0.5)
        check(uds(can, 0x10, 0x02) == NOT_NOW, f"nor in {name}")
    can.cyclic(POWER_MODE, 0.1, None)
    time.sleep(1.0)  # its deadline is 300 ms
    check(uds(can, 0x10, 0x02) == NOT_NOW, "nor with the power master silent")
    can.cyclic(POWER_MODE, 0.1, lambda: mode(1))
    end = time.monotonic() + 4
    while (answer := uds(can, 0x10, 0x02)) == NOT_NOW and time.monotonic() < end:
        time.sleep(0.05)
    check(answer[:2] == b"\x50\x02", "programming session once parked")
    time.sleep(1.0)
    at = can.mark()
    can.wait(lambda f: False, 0.5)
    check(not [f for f in can.frames[at:] if f.id == STEERING], "the boot manager has the bus")
    check(uds(can, 0x3E, 0x00) == b"\x7e\x00", "and answers on the same ids")
    check(uds(can, 0x11, 0x01)[:1] == b"\x51", "reset out of it")
    check(can.wait(lambda f: f.id == STEERING), "back in the application")
print("h723_node on the simulated board: all checks passed")
