"""domain on the PC, started by each test that asks for it: both cores, their bus, and a look into their memory."""
import argparse
import re
import struct
import subprocess
import time
from pathlib import Path

import blobly
import pytest

import bench  # boards/linux

PROJECT = Path(__file__).parents[3] / "test" / "diag_bench.blobnet"


def pytest_addoption(parser):
    parser.addoption("--chip", help="boards/linux/build/chip")
    parser.addoption("--image", action="append", help="a core's image, core 0's first")
    parser.addoption("--can", help="the CAN interface to be on, instead of a software bus")


@pytest.fixture
def node(pytestconfig):
    """A crash that a test has not taken out of `crashed` fails it."""
    options = argparse.Namespace(**{name: pytestconfig.getoption(name) for name in ("chip", "image", "can")})
    with bench.Node(options) as node:
        yield node
        trouble = list(node.trouble())
    assert not trouble


@pytest.fixture
def compute(node):
    """the node's bus, on which the bench's project keeps the network awake"""
    with blobly.Project(PROJECT, interfaces={"compute": node.interface, "edge": "inproc:edge"}) as net:
        yield net.channels.compute


class Words:
    """32-bit words of one core, by their names in its image"""

    def __init__(self, node, core, image, *names):
        self._node, self._core = node, core
        ask = [a for name in names for a in ("-ex", f"output (unsigned long)&{name}", "-ex", "echo \\n")]
        said = subprocess.run(["gdb", "-nx", "-batch", *ask, image], capture_output=True, text=True, check=True)
        self._at = [int(a) for a in re.findall(r"^(\d+)$", said.stdout, re.M)]
        assert len(self._at) == len(names), said.stderr

    def read(self):
        with open(f"/proc/{self._node.cores()[self._core]}/mem", "rb", buffering=0) as memory:
            low = min(self._at)
            memory.seek(low)
            raw = memory.read(max(self._at) + 4 - low)
        return [struct.unpack_from("<I", raw, at - low)[0] for at in self._at]


class Blocks:
    """What both cores have counted: `good`, `bad` and `missing` by the service, `last` the number of its last
    block, `dropped` by core 1, which found every buffer in use."""

    FIELDS = "good", "bad", "missing", "last"

    def __init__(self, node, images):
        self._service = Words(node, 0, images[0], *(f"gen__g_appmem_detail.model_detail.{f}" for f in self.FIELDS))
        self._producer = Words(node, 1, images[1], "g_bulk_tx_full")

    def look(self):
        """One in which every block up to the last is there once, whole or known to be dropped. The cores go on
        meanwhile, so a look can come between two of their counts: it gets a second to be such a one."""
        end = time.monotonic() + 1
        while True:
            dropped, = self._producer.read()
            good, bad, missing, last = self._service.read()
            if bad == 0 and good + missing == last + 1 and missing == dropped:
                return argparse.Namespace(good=good, dropped=dropped, sent=last + 1)
            assert time.monotonic() < end, f"{good} good, {bad} bad, {missing} missing, the last is {last}, {dropped} dropped"
            time.sleep(0.003)


@pytest.fixture
def blocks(node, pytestconfig):
    return Blocks(node, pytestconfig.getoption("image"))
