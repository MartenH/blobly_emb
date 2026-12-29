"""The node, started once for all the tests on a TAP interface. The PC there is its peer."""
import os
import signal
import subprocess
import time
from pathlib import Path

import pytest
from blobly import someip

SETUP_TAP = Path(__file__).parents[3] / "scripts" / "setup_tap.sh"
PEER, PEER_PORT = "192.168.77.190", 30491


def pytest_addoption(parser):
    parser.addoption("--chip", help="boards/linux/build/chip")
    parser.addoption("--image", help="the node's image")
    parser.addoption("--lua", help="Blobly Net's runner of Lua suites")


def cable(state):
    subprocess.run(["ip", "link", "set", "tap0", state], check=True)


@pytest.fixture(scope="session", autouse=True)
def node(pytestconfig):
    subprocess.run([SETUP_TAP, "tap0", PEER + "/24"], check=True, stdout=subprocess.DEVNULL)
    cable("down")
    chip = subprocess.Popen([pytestconfig.getoption("chip"), pytestconfig.getoption("image")],
                            env={**os.environ, "BLOB_ETH0": "tap0"}, stderr=subprocess.PIPE, text=True)
    try:
        time.sleep(2.5)  # its Ethernet thread waits for the link: past the watchdog's 1 s, and no hang (docs/watchdog.md)
        cable("up")
        assert someip.listen(3000, port=PEER_PORT).messages, "the node does not send"
        yield
    finally:
        chip.send_signal(signal.SIGTERM)
        said = chip.communicate(timeout=5)[1]
    assert chip.returncode == 0 and "chip: reset" not in said, said
