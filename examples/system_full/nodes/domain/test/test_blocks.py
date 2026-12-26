"""The blocks core 1 fills and ModelDetail, a service on core 0, takes, through a pool of 32 buffers in the memory the
cores share (docs/bulk-transport.md). Each word of a block follows from the block's number, so the service sees one that is
torn or missing. ../model_detail_bench.py looks at the same on the board, which has to stop core 0 for each look. Here
nothing stops, and a core can be stopped or made to crash on purpose. About fifteen seconds."""
import os
import re
import signal
import time

import pytest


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


def test_as_fast_as_the_cores_can(compute, blocks):
    before = blocks.look()
    for _ in range(5):
        crossed = bulkperf(compute)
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
def test_a_crash_in_the_middle(node, compute, blocks, core):
    """The chip restarts both cores, and the pool in the shared memory is as the crash left it."""
    compute.send(0x7F0, b"bulkperf")
    time.sleep(0.1)
    crashed = blocks.look()
    os.kill(node.cores()[core], signal.SIGSEGV)
    time.sleep(1)
    assert f"core {core} crashed" in node.crashed.pop()
    after = blocks.look()
    assert 0 < after.sent < crashed.sent
    time.sleep(0.5)
    assert blocks.look().good > after.good
