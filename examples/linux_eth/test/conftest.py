"""The node, started once for all the tests and switched off after them, on a TAP interface and a CAN bus of its own."""
import os
import signal
import socket
import struct
import subprocess
import time

import blobly
import pytest

pytest_plugins = ["blobly.pytest_plugin"]

SETUP_TAP = os.path.join(os.path.dirname(__file__), "../../../scripts/setup_tap.sh")


def pytest_addoption(parser):
    parser.addoption("--chip", help="boards/linux/build/chip")
    parser.addoption("--image", action="append", help="a core's image, core 0's first")


class Can:
    """The node's CAN bus: a datagram socket (driver/can/can_linux.c), each datagram a struct can_frame."""

    FRAME = struct.Struct("=IB3x8s")

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.sock.bind(path)
        self.node = None  # the node's end, another after each start

    def drain(self):
        self.sock.settimeout(0)
        try:
            while True:
                _, self.node = self.sock.recvfrom(128)
        except BlockingIOError:
            pass

    def send(self, ident, data):
        """a frame out; what arrived before it is read away"""
        self.drain()
        self.sock.sendto(self.FRAME.pack(ident, len(data), data), self.node)

    def expect(self, ident, timeout=1.0):
        """the data of the next frame `ident`"""
        end = time.monotonic() + timeout
        while (left := end - time.monotonic()) > 0:
            self.sock.settimeout(left)
            try:
                raw, self.node = self.sock.recvfrom(128)
            except TimeoutError:
                break
            if len(raw) == self.FRAME.size:
                got, n, data = self.FRAME.unpack(raw)
                if got == ident:
                    return data[:n]
        pytest.fail(f"no frame 0x{ident:X} on CAN within {timeout} s")

    def uds(self, *request):
        """a request whose answer fits one frame"""
        self.send(0x7A0, bytes([len(request), *request]).ljust(8, b"\0"))
        answer = self.expect(0x7A8)
        return answer[1 : 1 + answer[0]]


class Node:
    def __init__(self, chip, images, folder):
        self.can = Can(os.path.join(folder, "can0"))
        self.command = [chip, "-f", os.path.join(folder, "flash.bin"), *images]
        self.env = {**os.environ, "BLOB_CAN0": "unix:" + os.path.join(folder, "can0"), "BLOB_ETH0": "tap0"}

    def on(self):
        """power: what the flash holds is kept while it is off"""
        self.process = subprocess.Popen(self.command, env=self.env)
        self.announced = self.announcements()

    def off(self):
        assert self.process.poll() is None, "the node ended on its own"
        self.process.send_signal(signal.SIGTERM)
        assert self.process.wait(5) == 0

    def core(self):
        """core 0's process: chip starts one for each core, with its number, again after each reset"""
        with open(f"/proc/{self.process.pid}/task/{self.process.pid}/children") as f:
            for pid in f.read().split():
                with open(f"/proc/{pid}/cmdline", "rb") as command:
                    if command.read().split(b"\0")[1:2] == [b"0"]:
                        return int(pid)
        pytest.fail("no core 0")

    @staticmethod
    def announcements():
        """what the node says of itself as it comes up: DoIP's three announcements, half a second apart"""
        return blobly.doip_listen(3000)


@pytest.fixture(scope="session")
def node(request, tmp_path_factory):
    subprocess.run([SETUP_TAP, "tap0", "10.77.0.1/24"], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["ip", "route", "add", "224.0.0.0/4", "dev", "tap0"], check=True)  # where the PC's groups are
    chip, images = request.config.getoption("--chip"), request.config.getoption("--image")
    n = Node(chip, images, str(tmp_path_factory.mktemp("node")))
    n.on()
    yield n
    n.off()


@pytest.fixture
def can(node):
    return node.can
