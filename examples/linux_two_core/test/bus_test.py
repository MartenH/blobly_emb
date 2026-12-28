#!/usr/bin/env python3
"""bus_test.py <chip> <image>... - the node checked from its buses (`make test`): the application on both
cores, the events queued between them, a bus on each, a knob and a fan on core 0's pins with the FB between
them on core 1, the diagnostic server, the shell, a reset, a crash, a
hang of a thread and of everything on each core, which the watchdog ends, the persisted count and going to sleep, alone on the bus and not. A bus is a datagram socket this program holds
(driver/can/can_linux.c), so it needs no CAN driver. About forty seconds."""
import contextlib
import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

SPEED, WARNING, VERDICT, WORK, STARTS, CPU_LOAD = 0x200, 0x100, 0x101, 0x102, 0x103, 0x7E0
ORDER, ORDERS = 0x201, 0x104
QUEUE = 8  # the orders that can wait for core 1
NEAR, NEAR_BACK, FAR, FAR_BACK = 0x300, 0x301, 0x302, 0x303  # core 1's bus
FAR_ID, FAR_BACK_ID = 0x51, 0x52  # their E2E data ids
KNOB, FAN = 0, 1  # the io points' channels, as boot() configures them (gen/loom_gen.v)
OK, TIMEOUT, INTEGRITY = 1, 2, 3  # RxStatus
HANG_ORDER = 0xFFFFFFFF  # app/fbs.v hang_order
HUNG, WATCHDOG, SILENT = 8, 9, 10  # ecu/crash.v crash_hung, crash_watchdog, crash_silent
COMM, APP, IO = 1, 2, 3  # threads, as gen/trace-manifest.csv numbers them
SAT_MAIN = 2  # core 1's, after its comm thread
PEER_NM = 0x510  # another node's network management ([nm] peers)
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


def words(f):
    return struct.unpack("<II", f[2])


def warns(bus, kph, on):
    """whether the warning comes to be `on` for a speed. Frames come in turn, so those that waited unread, sent
    before the speed was, are passed over: up to net.unix.max_dgram_qlen of them, 512 where systemd runs"""
    end = time.monotonic() + 1
    while time.monotonic() < end:
        bus.send(SPEED, struct.pack("<II", kph, 0))
        f = bus.frame(WARNING, 1)
        if f and words(f)[0] == on:
            return True
    return False


def crash(bus):
    """what this start says of a crash before it (ecu/crash.v), 28 bytes"""
    answer = bus.uds(0x22, 0x01, 0x21) or b""
    return answer[3:] if answer[:3] == b"\x62\x01\x21" else None


def hangs(bus, image, chip):
    """a thread that loops, seen by the tick, and one with the interrupts off, seen by the hardware alone. The
    chip takes one as long as a loaded PC needs to notice, so only the least time is checked. Then the same of
    core 1: its thread is seen by its own tick, and all of it by core 0"""
    silence = bus.shell("watch")
    check(
        all(name in silence for name in ("(core 1) ", "comm ", "app ")),
        "the shell says how long each thread, and core 1, has been silent",
    )
    print("    " + silence.strip().replace("\n", "\n    "))
    loop, size = symbol(image, "shell_hang")

    bus.drain()
    bus.send(0x7F0, b"hang")
    check(restarted(bus, 4), "the comm thread loops: the node restarts")
    did = crash(bus) or bytes(28)
    late = int.from_bytes(did[24:28], "big")
    check(
        did[:2] == b"\x00\x01" and did[3] == 1 and did[6] == HUNG and did[2] == COMM
        and loop <= int.from_bytes(did[8:12], "big") < loop + size
        and late and late & ~(1 << COMM - 1 | 1 << APP - 1 | 1 << IO - 1) == 0,
        f"read back as a hang, with the thread and the instruction that ran: {did.hex()}",
    )

    bus.drain()
    sent = time.monotonic()
    bus.send(0x7F0, b"hang_off")
    check(restarted(bus, 5, 15), "it loops with the interrupts off: the node restarts")
    check(time.monotonic() - sent > 5, "but not before the hardware watchdog's time")
    did = crash(bus) or bytes(28)
    check(did == b"\x00\x01\x00\x01\xff\xff" + bytes([WATCHDOG]) + bytes(21), f"read back as its reset: {did.hex()}")

    bus.drain()
    bus.send(ORDER, struct.pack("<II", HANG_ORDER, 0))
    check(restarted(bus, 6), "a handler on core 1 never ends: the node restarts")
    did = crash(bus) or bytes(28)
    late = int.from_bytes(did[24:28], "big")
    check(
        did[:4] == bytes((1, 2, SAT_MAIN, 1)) and did[4:6] != b"\xff\xff" and did[6] == HUNG and late >> SAT_MAIN - 1 & 1,
        f"read back as core 1's, with the thread and the handler: {did.hex()}",
    )

    bus.drain()
    os.kill(core_pids(chip)[1], signal.SIGSTOP)
    check(restarted(bus, 7), "core 1 stops altogether: the node restarts")
    did = crash(bus) or bytes(28)
    check(did == b"\x01\x02\x00\x01\xff\xff" + bytes([SILENT]) + bytes(21), f"read back as its silence: {did.hex()}")


def symbol(image, name):
    """where a function of an image is, and its size"""
    for line in subprocess.run(["nm", "-S", image], capture_output=True, text=True, check=True).stdout.splitlines():
        at = line.split()
        if at[-1] == name and len(at) == 4:
            return int(at[0], 16), int(at[1], 16)
    raise KeyError(name)


def core_pids(chip):
    """the cores' processes, core 0's first: chip starts them in that order"""
    with open(f"/proc/{chip.pid}/task/{chip.pid}/children") as f:
        return sorted(map(int, f.read().split()))


def starts(bus):
    """the persisted count, once the node has counted this start"""
    end = time.monotonic() + 5
    while time.monotonic() < end:
        f = bus.frame(STARTS, 1)
        if f and words(f)[0]:
            return words(f)[0]
    return None


def restarted(bus, start, within=8):
    """the node is up again, in its `start`th start: its frames go on for a while where only core 1 has stopped"""
    end = time.monotonic() + within
    while (left := end - time.monotonic()) > 0:
        f = bus.frame(STARTS, left)
        if f and words(f)[0] == start:
            return bus.frame(CPU_LOAD, 5) is not None
    return False


def cores(bus, seconds, when):
    """core 1's two threads, and what it says of the values that cross between the cores"""
    first, last = {}, {}
    end = time.monotonic() + seconds
    while (left := end - time.monotonic()) > 0:
        f = bus.recv(left)
        if f and f[1] in (VERDICT, WORK):
            first.setdefault(f[1], f)
            last[f[1]] = f
    if not check(len(first) == 2, f"core 1's frames are on the bus {when}"):
        return
    for ident, per_second, what in (
        (WORK, 10, "core 1's long computation runs"),
        (VERDICT, 1000, "above it, core 1's 1 ms handler looks at the value from core 0"),
    ):
        rate = (words(last[ident])[0] - words(first[ident])[0]) / (last[ident][0] - first[ident][0])
        check(0.85 * per_second <= rate <= 1.15 * per_second, f"{what} {when}: {rate:.0f} a second")
    check(words(last[VERDICT])[1] == 0, f"both directions between the cores keep coming, nothing torn or older than the one before {when}")


def orders(bus, chip, when):
    """every order reaches core 1 and its answer core 0, once and in turn, and what a full queue drops is counted"""

    def order(n):
        bus.send(ORDER, struct.pack("<II", n, 0))

    def tally(want):
        """what core 0 has counted, (taken, lost), once that is `want` or nothing more comes"""
        said = (0, 0)
        while said != want and (f := bus.frame(ORDERS, 1)):
            said = words(f)
        return said

    # never more on the way than the queue holds, so none may be lost
    sent, taken = 0, 0
    while taken < 1000:
        while sent < min(taken + QUEUE, 1000):
            sent += 1
            order(sent)
        f = bus.frame(ORDERS, 1)
        if not f or words(f)[0] <= taken or words(f)[1]:
            break
        taken = words(f)[0]
    check(taken == 1000, f"1000 orders pass through both cores in turn, none lost {when}: {taken}")

    core_1 = core_pids(chip)[1]
    os.kill(core_1, signal.SIGSTOP)
    for n in range(1001, 1021):
        order(n)
    bus.uds(0x3E, 0x00)  # answered: core 0 has had the orders before it
    os.kill(core_1, signal.SIGCONT)
    said = tally((1000 + QUEUE, 0))
    check(said == (1000 + QUEUE, 0), f"of 20 sent while core 1 stands still, the {QUEUE} its queue holds arrive {when}: {said}")
    order(1021)
    said = tally((1009, 12))
    check(said == (1009, 12), f"the next one says that 12 were lost {when}: {said}")


def crc(data_id, data, at):
    """AUTOSAR E2E Profile 1's, the byte at `at` left out: it holds the CRC"""
    c = 0
    for byte in (data_id & 255, data_id >> 8, *data[:at], *data[at + 1 :]):
        c ^= byte
        for _ in range(8):
            c = (c << 1 ^ 0x1D if c & 0x80 else c << 1) & 255
    return c


def second_bus(bus1, when):
    """core 1's bus: a value answered on core 1, and one that core 0 checks and answers"""
    count, last = 0, None

    def far(value, spoil=0):
        nonlocal count
        data = bytearray([value & 255, value >> 8, 0, count])
        data[2] = crc(FAR_ID, data, 2) ^ spoil
        bus1.send(FAR, data)
        count = (count + 1) % 15

    def answers(value, status, feed=lambda: None):
        """core 0 comes to answer `value`, `status` to what `feed` sends, no answer damaged or missing on the way"""
        nonlocal last
        for _ in range(50):
            feed()
            f = bus1.frame(FAR_BACK, 1)
            if not f or f[2][3] != crc(FAR_BACK_ID, f[2], 3) or (last is not None and f[2][4] != (last + 1) % 15):
                return False
            last = f[2][4]
            if struct.unpack("<HB", f[2][:3]) == (value + 1, status):
                return True
        return False

    bus1.drain()
    bus1.frame(NEAR_BACK, 1)  # from this start: what waited unread may be from one before, whose address is gone
    bus1.send(NEAR, struct.pack("<I", 41))
    end = time.monotonic() + 1
    while (f := bus1.frame(NEAR_BACK, 1)) and f[2] != struct.pack("<I", 42) and f[0] < end:
        pass
    check(f and f[2] == struct.pack("<I", 42), f"core 1 answers on the bus it drives {when}")
    ok = all(answers(value, OK, lambda: far(value)) for value in range(500, 515))
    check(ok, f"so does core 0, whose frames cross core 1 {when}")
    check(answers(0, INTEGRITY, lambda: far(500, spoil=1)), f"core 0 finds a wrong CRC in one {when}")
    check(answers(515, OK, lambda: far(515)), f"takes the next good one {when}")
    check(answers(0, TIMEOUT), f"and notices when they stop {when}")


@contextlib.contextmanager
def simulated_pins(chip):
    """core 0's pins, words of its memory (driver/io/io_sim.c): the memory, and where they are"""
    with open(f"/proc/{core_pids(chip)[0]}/mem", "r+b", buffering=0) as mem:
        yield mem, symbol(sys.argv[2], "blob_sim_io")[0]


def turn(mem, at, count):
    mem.seek(at + 4 * KNOB)
    mem.write(struct.pack("<I", count))


def pins(chip, when):
    """the FB that turns the fan by the knob is on core 1"""
    with simulated_pins(chip) as (mem, at):

        def follows(count):
            turn(mem, at, count)
            end = time.monotonic() + 1
            while time.monotonic() < end:
                mem.seek(at + 4 * FAN)
                if struct.unpack("<I", mem.read(4))[0] == count // 4:
                    return True
                time.sleep(0.005)
            return False

        # the fan starts at its init, 150, which none of these is
        ok = [follows(count) for count in (2000, 400, 0, 3999)]
    check(all(ok), f"core 1 turns core 0's fan with core 0's knob {when}: {ok}")


def silenced(bus, bus1):
    """CommunicationControl holds both cores' buses"""
    bus.uds(0x10, 0x03)
    check(bus.uds(0x28, 0x03, 0x01) == b"\x68\x03", "the application's frames are switched off")
    time.sleep(0.05)
    bus1.drain()
    check(not bus.frame(WARNING, 0.5) and not bus1.recv(0.01), "none comes on either core's bus")
    check(bus.uds(0x28, 0x00, 0x01) == b"\x68\x00", "and on again")
    check(bus.frame(WARNING, 1) and bus1.frame(NEAR_BACK, 1) and bus1.frame(FAR_BACK, 1), "both have them")


def sleep(bus, bus1, chip):
    """released by the FB on core 1, the node leaves both its buses alone until another node wakes it
    (REQ-COM-007), or that FB"""
    check(warns(bus, 100, on=0), "100 km/h: the warning is off")
    with simulated_pins(chip) as (mem, at):
        turn(mem, at, 4095)
    end = time.monotonic() + 3
    while (last := bus.recv(0.5)) and last[0] < end:
        pass
    check(not last, "its bus released, the node falls silent")
    bus1.drain()
    bus.send(SPEED, struct.pack("<II", 130, 0))
    bus.send(0x7F0, b"uptime")
    bus1.send(NEAR, struct.pack("<I", 6))
    check(not bus.recv(2.5), "asleep it sends nothing, whatever it is told or asked")
    check(not bus1.recv(0.01), "nor on core 1's bus")

    bus.send(PEER_NM, [0x10, 0, 0, 0, 0, 0, 0, 0])
    frames, end = [], time.monotonic() + 0.25  # before it sleeps again
    while (left := end - time.monotonic()) > 0:
        if f := bus.recv(left):
            frames.append(f)
            if f[1] == 0x7F1:
                bus.send(0x7F2, [0x30, 0, 0])
    for ident, what in ((WARNING, "WarningFrame"), (STARTS, "StartsFrame"), (VERDICT, "VerdictFrame"), (WORK, "WorkFrame")):
        n = sum(f[1] == ident for f in frames)
        check(1 <= n <= 3, f"another node wakes it: {what} every 100 ms again and none saved up, {n} in 250 ms")
    check([words(f)[0] for f in frames if f[1] == WARNING][:1] == [1], "the first one has the value of now: the warning is on")
    check(any(f[1] == 0x7F1 for f in frames), "the shell's answer comes too")
    check(bus1.frame(NEAR_BACK, 0.01) and bus1.frame(FAR_BACK, 0.01), "core 1's bus is awake again")
    end = time.monotonic() + 3
    while (last := bus.recv(0.5)) and last[0] < end:
        pass
    check(not last, "the other node silent, it sleeps again")
    with simulated_pins(chip) as (mem, at):
        turn(mem, at, 0)
    check(bus.frame(WARNING, 1), "the FB on core 1 needs the networks: the node wakes them itself")


def sleep_alone(bus, chip):
    """the node released while nobody takes its frames, as on a CAN bus where it is alone, and while it owes
    a tester that has gone an answer that cannot leave: it goes to sleep"""
    time.sleep(3)  # nothing read: the node's transmit queue fills
    bus.send(0x7C0, [0x02, 0x3E, 0x00, 0, 0, 0, 0, 0])
    with simulated_pins(chip) as (mem, at):
        turn(mem, at, 4095)
    time.sleep(2.5)  # the answer is given up after 1 s (N_As); timeout_ms and wait_sleep_ms are 300 and 150
    bus.drain()
    f = bus.recv(1)
    check(f is None, "released with its transmit queue full and an answer waiting, the node is asleep: nothing more is sent" + (f" but {f[1]:#x}" if f else ""))
    bus.send(0x501, [0x01, 0, 0, 0, 0, 0, 0, 0])  # another node's NM frame
    check(bus.frame(CPU_LOAD, 5) is not None, "another node wakes it: CpuLoad again")
    check((bus.uds(0x3E, 0x00) or b"")[:1] == b"\x7e", "and the next tester is answered")


def run(bus, bus1, chip):
    f = bus.frame(CPU_LOAD, 5)
    check(f is not None, "a CpuLoad frame within 5 s of the start")
    check(chip.poll() is None, "both cores run")
    cores(bus, 5, "while running")
    orders(bus, chip, "while running")
    second_bus(bus1, "while running")
    pins(chip, "while running")

    check(warns(bus, 130, on=1), "130 km/h: the warning is on")
    check(warns(bus, 100, on=0), "100 km/h: it is off")

    check((bus.uds(0x3E, 0x00) or b"")[:1] == b"\x7e", "tester present")
    check((bus.uds(0x10, 0x03) or b"")[:2] == b"\x50\x03", "the extended session")
    check(bus.uds(0x22, 0xF1, 0x90) == b"\x62\xf1\x90BLOBLY-LINUX-TWO-CORE", "DID F190, a multi-frame answer")
    check(bus.uds(0x22, 0x00, 0x01) == b"\x7f\x22\x31", "an unknown DID is refused, 0x31")
    silenced(bus, bus1)
    for line, want in (("help", "ps"), ("ps", "comm"), ("uptime", "up ")):
        said = bus.shell(line)
        check(want in said, f"the shell answers {line}")
        if line == "ps":
            print("    " + said.strip().replace("\n", "\n    "))

    check(starts(bus) == 1, "the persisted count says this is the first start")
    check(bus.uds(0x11, 0x01) == b"\x51\x01", "a reset is answered")
    bus.drain()
    check(bus.frame(CPU_LOAD, 5) is not None, "CpuLoad again after the reset")
    check(starts(bus) == 2, "the count outlived the reset: the second start")
    cores(bus, 3, "after the reset")
    orders(bus, chip, "after the reset")
    pins(chip, "after the reset")

    check(crash(bus) == bytes(28), "no crash before this start")
    os.kill(core_pids(chip)[1], signal.SIGSEGV)
    bus.drain()
    check(bus.frame(CPU_LOAD, 5) is not None, "core 1 crashes: the node restarts")
    did = crash(bus) or bytes(28)
    check(did[:2] == b"\x01\x02" and did[3] == 1 and did[6] == 3, f"the crash is read back as core 1's: {did.hex()}")
    check(starts(bus) == 3, "the third start")
    cores(bus, 3, "after the crash")
    orders(bus, chip, "after the crash")
    pins(chip, "after the crash")
    hangs(bus, sys.argv[2], chip)
    check(starts(bus) == 7, "the seventh start")
    cores(bus, 3, "after the hangs")
    second_bus(bus1, "after the hangs")
    # last: going to sleep flushes the count, which had to survive the crash without that
    sleep(bus, bus1, chip)
    sleep_alone(bus, chip)
    check(chip.poll() is None, "both cores run")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        bus, bus1 = (Bus(os.path.join(tmp, name)) for name in ("can0", "can1"))
        chip = subprocess.Popen(
            [sys.argv[1], "-f", os.path.join(tmp, "flash.bin"), *sys.argv[2:]],
            env={**os.environ, **{f"BLOB_CAN{n}": f"unix:{tmp}/can{n}" for n in (0, 1)}},
        )
        try:
            run(bus, bus1, chip)
        finally:
            chip.send_signal(signal.SIGTERM)
            chip.wait(5)
        check(chip.returncode == 0, "switched off")
    print("FAILED" if failed else "PASS: a two-core node of blobly_emb on Linux")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
