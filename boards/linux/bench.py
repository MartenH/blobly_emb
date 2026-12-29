#!/usr/bin/env python3
"""Runs a node's bench tests, scripts for blobly_net, on the Linux board instead of the bench.

    bench.py --bus can_net --image <core 0's> --image <core 1's> <test.lua or test_*.py>...

Each script runs unchanged, with a node of its own that starts with an erased flash: a Lua one by blobly_net's own
runner, on the project the script names, a Python one by pytest, on the project its pytest.ini names. The project's
bus --bus is the node's: with --can vcan0 both are on that interface (make vcan). Without it no CAN is needed:
blobly_net is on its software bus, UDP multicast on this machine, and this program passes frames between that and
the socket that is the node's bus (driver/can/can_linux.c). Another bus of the project gets what --attach says;
inproc:<name> is one with nobody else on it.
"""
import argparse
import os
import selectors
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
CAN_FRAME = struct.Struct("=IB3x")  # struct can_frame and canfd_frame, up to the data
CAN_EFF_FLAG = 0x80000000
CAN_MTU, CANFD_MTU = 16, 72
UDP_FRAME = struct.Struct("<IIBB")  # blobly_net's software bus (blobly/transport/udpbus.v): sender, id, flags, length
UDP_EXT, UDP_RTR, UDP_FD = 1, 2, 4
GROUP = "239.63.42.1"


class SoftwareBus:
    """blobly_net's software bus joined to the node's: a socket bound at `path`."""

    def __init__(self, path):
        self._can = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self._can.bind(path)
        self._node = None  # its address, known once it has sent
        self._udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._udp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._udp.bind(("", 0))  # a port of this run's own
        self._udp.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton(GROUP) + bytes(4))
        self._port, self._id = self._udp.getsockname()[1], int.from_bytes(os.urandom(4), "little")
        self.interface, self.lost = f"udp:{GROUP}:{self._port}", None
        self._stop, self._stopped = os.pipe()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def _run(self):
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(self._can, selectors.EVENT_READ, self._from_node)
                ready.register(self._udp, selectors.EVENT_READ, self._to_node)
                ready.register(self._stop, selectors.EVENT_READ, None)
                while True:
                    for key, _ in ready.select():
                        if key.data is None:
                            return
                        key.data()
        except OSError as e:
            self.lost = e

    def _from_node(self):
        raw, self._node = self._can.recvfrom(128)
        if len(raw) not in (CAN_MTU, CANFD_MTU):
            return  # the empty one that says where the node is
        id, n = CAN_FRAME.unpack_from(raw)
        flags = (UDP_EXT if id & CAN_EFF_FLAG else 0) | (UDP_FD if len(raw) == CANFD_MTU else 0)
        frame = UDP_FRAME.pack(self._id, id & 0x1FFFFFFF, flags, n) + raw[CAN_FRAME.size:][:n]
        self._udp.sendto(frame, (GROUP, self._port))

    def _to_node(self):
        raw = self._udp.recv(128)
        if len(raw) < UDP_FRAME.size:
            return
        sender, id, flags, n = UDP_FRAME.unpack_from(raw)
        data = raw[UDP_FRAME.size:]
        if sender == self._id or flags & UDP_RTR or n != len(data) or not self._node:
            return
        size = (CANFD_MTU if flags & UDP_FD else CAN_MTU) - CAN_FRAME.size
        if n > size:
            return
        try:
            self._can.sendto(CAN_FRAME.pack(id | (CAN_EFF_FLAG if flags & UDP_EXT else 0), n) + data.ljust(size, b"\0"),
                             self._node)
        except ConnectionRefusedError:
            pass  # the node is restarting: nobody is there to receive it

    def close(self):
        os.close(self._stopped)
        self._thread.join(5)
        self._can.close()
        self._udp.close()
        os.close(self._stop)


# crash_signal.c, tick.c and chip.c: what restarts a node that no tester asked to
FAILED = " crashed: ", "threads late", " is silent", "reset by the watchdog"


class Node:
    """The node's cores under `chip`, and the interface blobly_net finds them on."""

    def __init__(self, args):
        self._cmd = [os.path.abspath(args.chip), "-f", "flash.bin", *map(os.path.abspath, args.image)]
        self._can, self._bus, self.crashed = args.can, None, []

    def __enter__(self):
        self._dir = tempfile.TemporaryDirectory(prefix="linux_bench.")
        self.interface = can = self._can
        if not can:
            path = os.path.join(self._dir.name, "can0")
            self._bus = SoftwareBus(path)
            self.interface, can = self._bus.interface, "unix:" + path
        self._chip = subprocess.Popen(self._cmd, cwd=self._dir.name, env={**os.environ, "BLOB_CAN0": can},
                                      stderr=subprocess.PIPE, text=True)
        self._said = threading.Thread(target=self._listen, daemon=True)
        self._said.start()
        time.sleep(1)
        return self

    def _listen(self):
        """What the node says, passed on. A crash or a hang restarts it, so a test might not notice."""
        for line in self._chip.stderr:
            print("  node: " + line, end="", flush=True)
            if any(it in line for it in FAILED):
                self.crashed.append(line.strip())

    def cores(self):
        """The cores' processes, core 0's first: chip starts them in that order, and the kernel lists them in it.
        A reset makes new ones."""
        with open(f"/proc/{self._chip.pid}/task/{self._chip.pid}/children") as f:
            return [int(pid) for pid in f.read().split()]

    def trouble(self):
        """What went wrong with the node, whatever the tests found."""
        if self._chip.poll() is not None:
            yield "the node stopped"
        if self._bus and self._bus.lost:
            yield f"its bus was lost: {self._bus.lost}"
        yield from self.crashed

    def __exit__(self, *_):
        self._chip.send_signal(signal.SIGTERM)
        self._chip.wait(5)
        self._said.join(5)
        if self._bus:
            self._bus.close()
        self._dir.cleanup()


def build_runner(net, out):
    check = '. "$0" && require_blobly_net "$1"'
    subprocess.run(["sh", "-c", check, os.path.join(HERE, "../../scripts/blobly_net_check.sh"), net], check=True)
    subprocess.run(["v", "-enable-globals", "-o", out, os.path.join(net, "cmd/script/run.v")], check=True)


def run(script, args, runner):
    """One script on a node of its own. True when all its tests passed and the node ran through them."""
    print(f"== {os.path.basename(script)}", flush=True)
    with Node(args) as node:
        rows = [f"{args.bus}={node.interface}", *args.attach]
        if script.endswith(".py"):
            tester = [args.python, "-B", "-m", "pytest", *("--blobly-interface=" + r for r in rows)]
        else:
            tester = [runner, *(w for r in rows for w in ("--interface", r))]
        ok = subprocess.run([*tester, script]).returncode == 0
        trouble = list(node.trouble())
    for why in trouble:
        print(f"  FAIL: {why}")
    return ok and not trouble


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blobly-net", metavar="DIR", default=os.path.join(HERE, "../../third_party/blobly_net"),
                   help="a checkout of blobly_net, instead of the one of make deps-blobly-net")
    p.add_argument("--python", default=os.path.join(HERE, "../../third_party/blobly-py/bin/python"),
                   help="a Python with blobly and pytest, instead of the one of make deps-blobly-py")
    p.add_argument("--bus", required=True, metavar="NAME", help="the project's bus that is the node's")
    p.add_argument("--image", action="append", required=True, help="a core's image, core 0's first")
    p.add_argument("--chip", default=os.path.join(HERE, "build/chip"))
    p.add_argument("--can", metavar="INTERFACE", help="the CAN interface both are on, instead of a software bus")
    p.add_argument("--attach", action="append", default=[], metavar="NAME=INTERFACE", help="another bus of the project")
    p.add_argument("script", nargs="+")
    args = p.parse_args()
    if any(s.endswith(".py") for s in args.script) and not os.access(args.python, os.X_OK):
        p.error(f"there is no {args.python}: make deps-blobly-py, or --python")
    with tempfile.TemporaryDirectory(prefix="linux_bench.") as tmp:
        runner = os.path.join(tmp, "run")
        build_runner(args.blobly_net, runner)
        failed = [s for s in args.script if not run(s, args, runner)]
    print("FAILED: " + ", ".join(map(os.path.basename, failed)) if failed else "PASS: every bench test, on the Linux board")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
