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
STAGE, APP_SIZE, START_CELL = 0x60000000, 0xA0000, 0x203FFFC0  # boards/sim_m7/bootmap.h
COUNTER, COUNTER_HZ = 0x40028018, 25_000_000  # the clock of board_now_us (board.c)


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

    def caught_up(self):
        """A mark with every frame in that a node the debugger holds has sent: a busy PC reads them later."""
        at = -1
        while at != self.mark():
            at = self.mark()
            time.sleep(0.1)
        return at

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
            got, at = self._message(rx, tx, at, end)
            if got[:1] != b"\x7f" or got[2:] != b"\x78":
                return got

    def shell(self, line, ids, timeout=10.0):
        """One line to the node's shell, and its answer; `ids` as [shell] in ecu.toml: in, out, fc."""
        at = self.mark()
        self.send(ids[0], line.encode())
        return self._message(ids[1], ids[2], at, time.monotonic() + timeout)[0].decode()

    def _message(self, rx, fc, at, end):
        """The next ISO-TP message on `rx`, its flow control sent on `fc`, and where the frames after it begin."""
        f = self._next(rx, at, end)
        at = self.frames.index(f) + 1
        if f.data[0] >> 4 == 0:
            n = f.data[0] & 0xF
            return (f.data[1:1 + n] if n else f.data[2:2 + f.data[1]]), at
        assert f.data[0] >> 4 == 1, f"not the start of an answer: {f}"
        n = (f.data[0] & 0xF) << 8 | f.data[1]
        got, seq = f.data[2:], 1
        self.send(fc, bytes([0x30, 0, 0]))
        while len(got) < n:
            f = self._next(rx, at, end)
            at = self.frames.index(f) + 1
            assert f.data[0] == 0x20 | seq & 0xF, f"consecutive frame {seq}: {f}"
            got, seq = got + f.data[1:], seq + 1
        return got[:n], at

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
        self._done("Qqemu.PhyMemMode:1")  # else it reads what the stopped code may, by the MPU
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

    def read(self, addr, n):
        """`n` bytes of memory, whatever the stopped code may reach."""
        return bytes.fromhex(self._ask(f"m{addr:x},{n:x}"))

    def word(self, addr):
        return struct.unpack("<I", self.read(addr, 4))[0]

    def write(self, addr, data):
        for i in range(0, len(data), 512):
            part = data[i:i + 512]
            self._done(f"M{addr + i:x},{len(part):x}:{part.hex()}")

    def run_to(self, addr):
        """Lets the machine run until it reaches the instruction at `addr`."""
        self._done(f"Z0,{addr:x},2")
        self._ask("c")
        self._done(f"z0,{addr:x},2")
        if self.reg(15) != addr:
            raise AssertionError(f"stopped at {self.reg(15):#x}, not at {addr:#x}")


# CFSR, why a processor fault came: by the memory map, on the bus, by the instruction
IACCVIOL, DACCVIOL, MSTKERR, PRECISERR, UNDEFINSTR = 1 << 0, 1 << 1, 1 << 4, 1 << 9, 1 << 16


class Crash:
    """The record of a crash, as a `[[did]] crash = true` answers it (ecu/crash.v)."""

    SIZE = 28

    def __init__(self, raw):
        (self.core, self.cores, self.thread, self.count, self.handler, self.exception, self.vector, self.pc,
         self.lr, self.address, self.cfsr, self.hfsr) = struct.unpack(">BBBBHBBIIIII", raw)
        self.raw = raw

    def __repr__(self):
        return " ".join(f"{k}={v:#x}" for k, v in vars(self).items() if k != "raw")


class Misdeeds:
    """Application code that misbehaves (misdeeds.c), run in the place of a handler. It is built to run at
    `addr`, which has to be in the image's erased flash."""

    RUN_COUNT = 4  # tx_thread_run_count's place in ThreadX's TX_THREAD

    def __init__(self, node, addr=0xBF000):  # the last 4 KB of the application's slot
        src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "misdeeds.c")
        with tempfile.TemporaryDirectory(prefix="misdeeds.") as tmp:
            elf, raw = os.path.join(tmp, "misdeeds.elf"), os.path.join(tmp, "misdeeds.bin")
            subprocess.run(["arm-none-eabi-gcc", "-mcpu=cortex-m7", "-mfpu=fpv5-d16", "-mfloat-abi=hard", "-mthumb",
                            "-Os", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-infinite-recursion",
                            "-fno-optimize-sibling-calls", "-ffreestanding", "-nostdlib", "-Wl,-e,store", f"-Wl,-Ttext={addr:#x}", "-o", elf, src],
                           check=True)
            subprocess.run(["arm-none-eabi-objcopy", "-O", "binary", elf, raw], check=True)
            with open(raw, "rb") as f:
                self.code = f.read()
            self.at = {name: at & ~1 for name, at in symbols(elf).items()}
        self.node, self.addr = node, addr

    def run(self, handler, name, *args, first=None, watch=None, then="crash_entry", interrupts=None):
        """The next call of `handler` goes to a misdeed, or to the function `name` of the image, with `args`.
        With `first`, that function is called with those arguments just before, in the same call of the handler,
        and the call is one where it does not answer 0.
        Returns once the node reaches `then`:
        whether the memory `watch` (address, bytes) is as it was, and how often the thread with the
        control block `interrupts` ran meanwhile."""
        at = self.at[name] if name in self.at else self.node.symbol(name) & ~1
        with self.node.debugger() as d:

            def go(args, back):
                for r, v in enumerate(args):
                    d.set_reg(r, v)
                d.set_reg(14, back)
                d.set_reg(15, at)

            for _ in range(100):
                start = self.node.symbol(handler) & ~1
                d.run_to(start)
                back = d.reg(14)
                if first is None:
                    break
                go(first, start | 1)  # which returns to the handler's first instruction
                d.run_to(start)
                if d.reg(0) != 0:
                    break
                d.set_reg(15, back & ~1)  # as if the handler had returned
            else:
                raise AssertionError(f"{name}{first} answers 0 in every call of {handler}")
            have = d.read(self.addr, len(self.code))
            if have not in (self.code, b"\xff" * len(self.code)):
                raise AssertionError(f"the image has something at {self.addr:#x}")
            d.write(self.addr, self.code)
            go(args, back)

            def look():
                runs = d.word(self.node.symbol(interrupts) + self.RUN_COUNT) if interrupts else 0
                return d.read(*watch) if watch else b"", runs
            kept, before = look()
            d.run_to(self.node.symbol(then) & ~1)
            now, after = look()
            for bus in self.node.buses:  # so a frame that comes from here on was sent after `then`
                bus.caught_up()
        return now == kept, after - before


def symbols(elf):
    """The address of every function and variable of an ELF file."""
    rows = subprocess.run(["arm-none-eabi-nm", elf], check=True, capture_output=True, text=True)
    return {r[2]: int(r[0], 16) for r in map(str.split, rows.stdout.splitlines()) if len(r) == 3}


class Node:
    """`with Node(build_dir, buses=1) as n:`: the node's boot manager and application, running."""

    def __init__(self, build, buses=1):
        self.build, self.nbuses, self.buses = build, buses, []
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

    def failed_starts(self):
        """How many starts in a row have failed; None once the application has run well (bootcell.h)."""
        with self.debugger() as d:
            magic, word = struct.unpack("<II", d.read(START_CELL, 8))
        return word & 0xFF if magic else None

    def ran_well(self):
        """Has this start count as one that ran well, as the application says itself after 10 s. For a test
        that crashes the node more often than the boot manager lets a start fail."""
        with self.debugger() as d:
            d.write(START_CELL, bytes(4))

    def pass_time(self, s):
        """Moves the image's clock `s` seconds on. Not the kernel's tick, nor the hardware watchdog."""
        with self.debugger() as d:
            d.write(COUNTER, struct.pack("<I", (d.word(COUNTER) + int(s * COUNTER_HZ)) & 0xFFFFFFFF))

    def symbol(self, name):
        """The address of a function or variable of the application image."""
        if not hasattr(self, "_symbols"):
            self._symbols = symbols(os.path.join(self.build, f"{self.name}.elf"))
        return self._symbols[name]

    def __exit__(self, *_):
        self._qemu.kill()
        self._qemu.wait()
        for b in self.buses:
            b._sock.close()
        self._dir.cleanup()
