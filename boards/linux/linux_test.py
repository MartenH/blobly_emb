#!/usr/bin/env python3
"""linux_test.py <chip> <image>... - examples/s32k358_threadx on the PC's board, checked from its bus
(boards/linux/Makefile, `make test`). What examples/s32k358_threadx/test/diag.lua asks of the board, asked
here with neither a CAN driver nor blobly_net: the node's bus is a datagram socket this program holds
(driver/can/can_linux.c). About half a minute."""
import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

CPU_LOAD, SAT_LOAD, XCORE = 0x7E0, 0x201, 0x202
FRAME = struct.Struct("=IB3x8s")  # struct can_frame

failed = 0


def check(ok, what):
    global failed
    print(("  ok: " if ok else "  FAIL: ") + what, flush=True)
    failed += not ok
    return ok


class Bus:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.sock.bind(path)
        self.node = None

    def recv(self, wait):
        """the next frame as (seconds, id, data), or None after `wait` seconds"""
        end = time.monotonic() + wait
        while (left := end - time.monotonic()) > 0:
            self.sock.settimeout(left)
            try:
                raw, self.node = self.sock.recvfrom(128)
            except TimeoutError:
                return None
            if len(raw) == FRAME.size:
                ident, n, data = FRAME.unpack(raw)
                return time.monotonic(), ident, data[:n]
        return None

    def frame(self, ident, wait):
        end = time.monotonic() + wait
        while (left := end - time.monotonic()) > 0:
            f = self.recv(left)
            if f and f[1] == ident:
                return f
        return None

    def send(self, ident, data):
        self.sock.sendto(FRAME.pack(ident, len(data), bytes(data)), self.node)

    def drain(self):
        while self.recv(0.001):
            pass

    def message(self, flow_id, answer_id, wait=1.5):
        """one ISO-TP message on answer_id, its flow control sent on flow_id"""
        f = self.frame(answer_id, wait)
        if not f:
            return None
        d = f[2]
        if d[0] >> 4 == 0:
            return d[1 : 1 + d[0]]
        size, got, sn = (d[0] & 15) << 8 | d[1], d[2:], 1
        self.send(flow_id, [0x30, 0, 0, 0, 0, 0, 0, 0])
        while len(got) < size:
            f = self.frame(answer_id, wait)
            if not f or f[2][0] != 0x20 | sn:
                return None
            got, sn = got + f[2][1:], (sn + 1) & 15
        return got[:size]

    def uds(self, *request):
        self.send(0x7C0, bytes([len(request), *request]).ljust(8, b"\0"))
        return self.message(0x7C0, 0x7C8)

    def shell(self, line):
        self.send(0x7F0, line.encode())
        return (self.message(0x7F2, 0x7F1) or b"").decode(errors="replace")


def two_words(f):
    return struct.unpack("<II", f[2])


def cores(bus, seconds, when):
    """core 1's work and both directions of the shared window, as the frames that core 0 sends say"""
    first, last = {}, {}
    end = time.monotonic() + seconds
    while (left := end - time.monotonic()) > 0:
        f = bus.recv(left)
        if f and f[1] in (SAT_LOAD, XCORE):
            first.setdefault(f[1], f)
            last[f[1]] = f
    if not check(len(first) == 2, f"SatLoadFrame and XcoreFrame are on the bus {when}"):
        return
    for ident, per_second, what in (
        (SAT_LOAD, 100, "core 1 counts its 10 ms handler"),
        (XCORE, 1000, "core 1 judges core 0's 1 ms signal"),
    ):
        a, b = two_words(first[ident]), two_words(last[ident])
        word = 0 if ident == SAT_LOAD else 1
        rate = (b[word] - a[word]) / (last[ident][0] - first[ident][0])
        check(0.9 * per_second <= rate <= 1.1 * per_second, f"{what} {when}: {rate:.0f} a second")
    check(two_words(last[XCORE])[0] == 0, f"nothing torn or older than the one before, in either direction {when}")


def run(bus, chip):
    check(bus.frame(CPU_LOAD, 5) is not None, "a CpuLoad frame within 5 s of the start")
    check(chip.poll() is None, "both cores run")

    last, gaps = bus.frame(CPU_LOAD, 3), []
    for _ in range(3):
        f = bus.frame(CPU_LOAD, 3)
        if not f or not last:
            break
        gaps.append(f[0] - last[0])
        last = f
    check(len(gaps) == 3 and all(0.95 <= g <= 1.05 for g in gaps), "CpuLoad once a second: " + ", ".join(f"{g:.3f}" for g in gaps))
    if last:
        print(f"  core loads: {last[2][0]} % and {last[2][1]} %")

    cores(bus, 5, "while running")

    check((bus.uds(0x3E, 0x00) or b"")[:1] == b"\x7e", "tester present")
    check((bus.uds(0x10, 0x03) or b"")[:2] == b"\x50\x03", "the extended session")
    check(bus.uds(0x22, 0xF1, 0x90) == b"\x62\xf1\x90BLOBLY-S32K358-FRDM", "DID F190, a multi-frame answer")
    check(bus.uds(0x22, 0x00, 0x01) == b"\x7f\x22\x31", "an unknown DID is refused, 0x31")
    for line, want in (("help", "ps"), ("ps", "comm"), ("uptime", "up ")):
        check(want in bus.shell(line), f"the shell answers {line}")

    check(bus.uds(0x11, 0x01) == b"\x51\x01", "a reset is answered")
    bus.drain()
    check(bus.frame(CPU_LOAD, 5) is not None, "CpuLoad again after the reset")
    check((bus.uds(0x3E, 0x00) or b"")[:1] == b"\x7e", "tester present after the reset")
    cores(bus, 3, "after the reset")
    check(chip.poll() is None, "both cores run")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "can0")
        bus = Bus(path)
        chip = subprocess.Popen(
            [sys.argv[1], "-f", os.path.join(tmp, "flash.bin"), *sys.argv[2:]],
            env={**os.environ, "BLOB_CAN0": "unix:" + path},
        )
        try:
            run(bus, chip)
        finally:
            chip.send_signal(signal.SIGTERM)
            chip.wait(5)
        check(chip.returncode == 0, "switched off")
    print("FAILED" if failed else "PASS: a two-core node of blobly_emb on Linux")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
