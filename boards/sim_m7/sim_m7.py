"""Run a node's simulated-board image (boards/sim_m7) in QEMU and talk to its CAN buses.

The image is the one the board runs, built with `make BOARD=sim_m7 BUILD=build/sim`: the same compiler,
the same RTOS and the same generated threads. Only the drivers under them differ. Each bus is a byte
stream carrying the frames of driver/can/can_sim.c. docs/simulated-board.md has the whole picture.
"""
import os
import socket
import struct
import subprocess
import tempfile
import threading
import time

SYNC = 0xB5
FD, EXT = 1, 2  # driver/can/can_port.h, CAN_FRAME_FD and CAN_FRAME_EXT
STAGE, APP_SIZE = 0x60000000, 0xA0000  # boards/sim_m7/bootmap.h


class Frame:
    def __init__(self, id, data, ext=False, fd=False, t=0.0):
        self.id, self.data, self.ext, self.fd, self.t = id, bytes(data), ext, fd, t

    def __repr__(self):
        return f"{self.t:7.3f} {self.id:X}{'x' if self.ext else ''} {self.data.hex(' ')}"

    def encode(self):
        body = bytes([(EXT if self.ext else 0) | (FD if self.fd else 0), len(self.data)])
        body += struct.pack("<I", self.id) + self.data
        return bytes([SYNC]) + body + bytes([sum(body) & 0xFF])


class Bus:
    """One bus of a running node: every frame it sent, and what the test sends it."""

    def __init__(self, sock, t0):
        self.frames = []
        self._sock, self._t0 = sock, t0
        self._cond = threading.Condition()
        self._cyclic = {}
        self._open = True
        for loop in (self._read, self._send_cyclic):
            threading.Thread(target=loop, daemon=True).start()

    def _read(self):
        buf = b""
        while True:
            try:
                got = self._sock.recv(4096)
            except OSError:
                got = b""
            if not got:
                self._open = False
                return
            buf += got
            while len(buf) >= 8:
                if buf[0] != SYNC or len(buf) >= 8 and buf[2] > 64:
                    buf = buf[1:]
                    continue
                end = 8 + buf[2]
                if len(buf) < end:
                    break
                if sum(buf[1:end - 1]) & 0xFF != buf[end - 1]:
                    buf = buf[1:]  # a reset cut a frame short
                    continue
                f = Frame(struct.unpack("<I", buf[3:7])[0], buf[7:end - 1], bool(buf[1] & EXT),
                          bool(buf[1] & FD), time.monotonic() - self._t0)
                buf = buf[end:]
                with self._cond:
                    self.frames.append(f)
                    self._cond.notify_all()

    def send(self, id, data, ext=False, fd=False):
        self._sock.sendall(Frame(id, data, ext, fd).encode())

    def send_bytes(self, raw):
        """Bytes on the stream as they are, for what is not a frame."""
        self._sock.sendall(raw)

    def cyclic(self, id, period_s, make):
        """Send make() on `id` every period_s, until make is None."""
        with self._cond:
            if make is None:
                self._cyclic.pop(id, None)
            else:
                self._cyclic[id] = [period_s, time.monotonic(), make]

    def _send_cyclic(self):
        while self._open:
            now = time.monotonic()
            with self._cond:
                due = [(i, c[2]) for i, c in self._cyclic.items() if c[1] <= now]
                for i, _ in due:
                    self._cyclic[i][1] = now + self._cyclic[i][0]
            for i, make in due:
                try:
                    self.send(i, make())
                except OSError:
                    return
            time.sleep(0.002)

    def mark(self):
        with self._cond:
            return len(self.frames)

    def wait(self, want, timeout=10.0, since=None):
        """The first frame from `since` (a mark; now when not given) that `want` accepts, or None."""
        i = self.mark() if since is None else since
        end = time.monotonic() + timeout
        with self._cond:
            while True:
                while i < len(self.frames):
                    if want(self.frames[i]):
                        return self.frames[i]
                    i += 1
                left = end - time.monotonic()
                if left <= 0 or not self._open:
                    return None
                self._cond.wait(left)

    def uds(self, req, tx, rx, timeout=10.0):
        """One diagnostic request (a Single Frame: past 7 bytes a CAN-FD one) and its answer, past any 0x78."""
        assert len(req) <= 62
        at = self.mark()
        if len(req) <= 7:
            self.send(tx, bytes([len(req)]) + bytes(req))
        else:
            size = next(n for n in (12, 16, 20, 24, 32, 48, 64) if n >= len(req) + 2)
            self.send(tx, (bytes([0, len(req)]) + bytes(req)).ljust(size, b"\0"), fd=True)
        end = time.monotonic() + timeout
        while True:
            f = self._next(rx, at, end)
            pci = f.data[0] >> 4
            if pci == 0:
                n = f.data[0] & 0xF
                got = f.data[1:1 + n] if n else f.data[2:2 + f.data[1]]
                at = self.frames.index(f) + 1
            elif pci == 1:
                n = (f.data[0] & 0xF) << 8 | f.data[1]
                got, seq, at = f.data[2:], 1, self.frames.index(f) + 1
                self.send(tx, bytes([0x30, 0, 0]))
                while len(got) < n:
                    f = self._next(rx, at, end)
                    at = self.frames.index(f) + 1
                    assert f.data[0] == 0x20 | seq & 0xF, f"consecutive frame {seq}: {f}"
                    got, seq = got + f.data[1:], seq + 1
                got = got[:n]
            else:
                raise AssertionError(f"not the start of an answer: {f}")
            if got[:1] == b"\x7f" and got[2:] == b"\x78":
                continue
            return got

    def _next(self, rx, at, end):
        f = self.wait(lambda f: f.id == rx, max(0.0, end - time.monotonic()), at)
        if f is None:
            raise AssertionError(f"no answer on 0x{rx:X}")
        return f


class Debugger:
    """`with node.debugger() as d:`: the machine stopped, over QEMU's gdb stub. It runs on when this ends.

    Enough to put the processor in a state no correct program reaches: stop at a function, change a
    register, let go. The image sees no debugger (DHCSR reads 0 on this machine).
    """

    def __init__(self, path):
        self._path, self._buf = path, b""

    def __enter__(self):
        self._sock = socket.socket(socket.AF_UNIX)
        self._sock.settimeout(20)
        self._sock.connect(self._path)
        self._ask("?")
        return self

    def __exit__(self, failed, *_):
        try:
            if not failed:
                self._ask("D")
        finally:
            self._sock.close()

    def _answer(self):
        while True:
            start = self._buf.find(b"$")
            end = self._buf.find(b"#", start) if start >= 0 else -1
            if end >= 0 and len(self._buf) >= end + 3:
                got, self._buf = self._buf[start + 1:end], self._buf[end + 3:]
                self._sock.sendall(b"+")
                return got.decode()
            more = self._sock.recv(4096)
            if not more:
                raise ConnectionError("QEMU closed its debug connection")
            self._buf += more

    def _ask(self, what):
        raw = what.encode()
        self._sock.sendall(b"$" + raw + b"#%02x" % (sum(raw) & 0xFF))
        return self._answer()

    def _done(self, what):
        got = self._ask(what)
        if got != "OK":
            raise AssertionError(f"QEMU's gdb stub answers {what!r} with {got!r}")

    def reg(self, n):
        """r0..r15 (13 the stack pointer, 15 the program counter)."""
        return struct.unpack("<I", bytes.fromhex(self._ask("g")[n * 8:n * 8 + 8]))[0]

    def set_reg(self, n, value):
        self._done(f"P{n:x}={struct.pack('<I', value).hex()}")

    def run_to(self, addr):
        """Lets the machine run until it reaches the instruction at `addr`."""
        self._done(f"Z0,{addr:x},2")
        self._ask("c")
        self._done(f"z0,{addr:x},2")
        if self.reg(15) != addr:
            raise AssertionError(f"stopped at {self.reg(15):#x}, not at {addr:#x}")


class Node:
    """`with Node(build_dir, buses=1) as n:`: the node's boot manager and application, running."""

    def __init__(self, build, buses=1):
        self.build, self.nbuses = build, buses
        self.name = os.path.basename(os.path.dirname(os.path.dirname(os.path.abspath(build))))

    def __enter__(self):
        self._dir = tempfile.TemporaryDirectory(prefix="sim_m7.")
        cmd = ["qemu-system-arm", "-M", "mps2-an500", "-display", "none", "-monitor", "none"]
        # as many MPU regions as board.mk states: this machine has 8 where the boards' Cortex-M7s have 16
        cmd += ["-global", "arm-cpu.pmsav7-dregion=16"]
        # the application slot as programmed at the factory: the image, the rest of the slot erased
        with open(os.path.join(self.build, f"{self.name}-factory.img"), "rb") as f:
            slot = f.read().ljust(APP_SIZE, b"\xff")
        image = os.path.join(self._dir.name, "slot.img")
        with open(image, "wb") as f:
            f.write(slot)
        cmd += ["-kernel", os.path.join(self.build, "boot", "boot.elf"),
                "-device", f"loader,file={image},addr={STAGE:#x},force-raw=on"]
        self._gdb = os.path.join(self._dir.name, "gdb")
        cmd += ["-gdb", f"unix:{self._gdb},server=on,wait=off"]
        listeners = []
        for i in range(self.nbuses):
            path = os.path.join(self._dir.name, f"can{i}")
            s = socket.socket(socket.AF_UNIX)
            s.bind(path)
            s.listen(1)
            s.settimeout(20)
            listeners.append(s)
            cmd += ["-serial", f"unix:{path}"]
        self._qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
        try:
            t0 = time.monotonic()
            self.buses = [Bus(s.accept()[0], t0) for s in listeners]
        except BaseException:
            self.__exit__()
            raise
        finally:
            for s in listeners:
                s.close()
        self.can = self.buses[0]
        return self

    def debugger(self):
        return Debugger(self._gdb)

    def symbol(self, name):
        """The address of a function or variable of the application image."""
        if not hasattr(self, "_symbols"):
            elf = os.path.join(self.build, f"{self.name}.elf")
            rows = subprocess.run(["arm-none-eabi-nm", elf], check=True, capture_output=True, text=True)
            self._symbols = {r[2]: int(r[0], 16) for r in map(str.split, rows.stdout.splitlines()) if len(r) == 3}
        return self._symbols[name]

    def __exit__(self, *_):
        self._qemu.kill()
        self._qemu.wait()
        for b in getattr(self, "buses", []):
            b._sock.close()
        self._dir.cleanup()
