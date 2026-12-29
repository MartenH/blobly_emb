"""h755_node's CAN shell on can_net (../ecu.toml [shell]): a command is one raw frame, its answer comes over ISO-TP.

On the PC `make linux` runs it with a node of its own. On the bench, with both banks flashed from one build and
the CANsub on can_net (../../../test/diag_bench.blobnet): <python with blobly and pytest> -m pytest test
"""
import re
import time

import pytest

COMMAND, ANSWER, FLOW_CONTROL = 0x7F0, 0x7F1, 0x7F2


@pytest.fixture
def shell(can_net):
    answers = can_net.isotp(tx=FLOW_CONTROL, rx=ANSWER)

    def run(command):
        can_net.send(COMMAND, command.encode())
        answer = answers.recv(3000)
        assert answer is not None, f"{command} is not answered"
        print(f"> {command}\n{answer.decode()}")
        return answer.decode()

    yield run
    answers.close()


def uptime(shell):
    minutes, seconds = re.match(r"up (\d+)m (\d+)s", shell("uptime")).groups()
    return int(minutes) * 60 + int(seconds)


@pytest.mark.parametrize("command, says", [("help", "bulkperf"), ("ps", "detail"), ("watch", "(core 1)")])
def test_a_built_in_command_is_answered(shell, command, says):
    assert says in shell(command)


def test_the_node_stays_up_through_bulkperf(shell):
    """bulkperf has the CM4 fill blocks one after another for 0.2 s, and the watchdog lets that core's thread be
    silent for 0.1 s (docs/watchdog.md)."""
    before, start = uptime(shell), time.monotonic()
    for _ in range(3):
        assert int(re.search(r"(\d+) blk in", shell("bulkperf")).group(1)) > 0
    time.sleep(1.5)  # so that a node that has restarted is behind
    assert uptime(shell) >= before + int(time.monotonic() - start) - 1
