"""The blocks core 1 fills and ModelDetail, a service on core 0, takes, through a pool of 32 buffers in the memory the
cores share (docs/bulk-transport.md). Each word of a block follows from the block's number, so the service sees one that is
torn or missing. ../model_detail_bench.py looks at the same on the board, which has to stop core 0 for each look. Here
nothing stops, and a core can be stopped or made to crash on purpose: each test starts a node of its own, which
`make linux` names. About fifteen seconds."""
import argparse
import os
import re
import signal
import struct
import subprocess
import time
from pathlib import Path

import blobly
import pytest

import bench  # boards/linux

PROJECT = Path(__file__).parents[3] / "test" / "diag_bench.blobnet"


@pytest.fixture
def node(pytestconfig):
    """h755_node on the PC, both cores. A crash that a test has not taken out of `crashed` fails it."""
    if not pytestconfig.getoption("image"):
        pytest.skip("looks into the memory of an h755_node on the PC: make linux")
    options = argparse.Namespace(**{name: pytestconfig.getoption(name) for name in ("chip", "image", "can")})
    with bench.Node(options) as node:
        yield node
        trouble = list(node.trouble())
    assert not trouble


@pytest.fixture
def bus(node):
    """can_net, on which the bench's project keeps the network awake"""
    with blobly.Project(PROJECT, interfaces={"can_net": node.interface, "canfd_net": "inproc:canfd_net"}) as net:
        yield net.channels.can_net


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


def test_every_block_arrives(blocks):
    """One a millisecond. The service gets to them in time only if core 1 wakes it (docs/xcore.md "The doorbell"): by
    itself it looks every 100 ms, and the pool is full after 32."""
    before = blocks.look()
    time.sleep(2)
    after = blocks.look()
    assert after.sent - before.sent > 1000
    assert after.good - before.good > 0.9 * (after.sent - before.sent)  # a busy PC may hold core 0 up for 32 ms


def bulkperf(can):
    """core 1 fills block after block for 200 ms: how many the service gave back"""
    with can.isotp(0x7F2, 0x7F1) as answer:
        can.send(0x7F0, b"bulkperf")
        said = answer.recv(3000).decode()
    return int(re.search(r"^(\d+) blk in", said, re.M)[1])


def test_as_fast_as_the_cores_can(bus, blocks):
    before = blocks.look()
    for _ in range(5):
        crossed = bulkperf(bus)
        assert crossed > 2000  # ten times its usual pace
        after = blocks.look()
        assert after.good - before.good >= crossed
        before = after


@pytest.mark.parametrize("core", [0, 1])
def test_a_core_that_stands_still(node, blocks, core):
    """Core 0 finds the 32 oldest when it goes on and is told of the rest by their numbers. Core 1 drops none."""
    before = blocks.look()
    os.kill(node.cores()[core], signal.SIGSTOP)
    time.sleep(0.3)
    os.kill(node.cores()[core], signal.SIGCONT)
    time.sleep(0.2)
    after = blocks.look()
    assert after.good > before.good
    assert (after.dropped - before.dropped > 100) == (core == 0)


@pytest.mark.parametrize("core", [0, 1])
def test_a_crash_in_the_middle(node, bus, blocks, core):
    """The chip restarts both cores, and the pool in the shared memory is as the crash left it."""
    bus.send(0x7F0, b"bulkperf")
    time.sleep(0.1)
    crashed = blocks.look()
    os.kill(node.cores()[core], signal.SIGSEGV)
    time.sleep(1)
    assert f"core {core} crashed" in node.crashed.pop()
    after = blocks.look()
    assert 0 < after.sent < crashed.sent
    time.sleep(0.5)
    assert blocks.look().good > after.good
