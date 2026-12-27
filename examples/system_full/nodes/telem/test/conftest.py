"""telem, started once for all the tests on a TAP interface. The PC there is both of its partners: the tester and sysnode."""
import os
import signal
import subprocess
import time
from pathlib import Path

import pytest
from blobly import someip

SYSTEM = Path(__file__).parents[3]
SETUP_TAP = SYSTEM.parents[1] / "scripts" / "setup_tap.sh"


def pytest_addoption(parser):
    parser.addoption("--chip", help="boards/linux/build/chip")
    parser.addoption("--image", help="telem's image")
    parser.addoption("--lua", help="Blobly Net's runner of Lua suites")


@pytest.fixture(scope="session")
def net():
    """the system's addresses, as sysgen wrote them"""
    lines = (SYSTEM / "gen-net.env").read_text().splitlines()
    return dict(line.split("=") for line in lines if not line.startswith("#"))


def cable(state):
    subprocess.run(["ip", "link", "set", "tap0", state], check=True)


@pytest.fixture(scope="session", autouse=True)
def node(pytestconfig, net):
    for partner in "TESTER_ADDR", "SYSNODE_ADDR":  # the PC sends from the first, unless a socket is bound to the other
        subprocess.run([SETUP_TAP, "tap0", net[partner] + "/24"], check=True, stdout=subprocess.DEVNULL)
    cable("down")
    chip = subprocess.Popen([pytestconfig.getoption("chip"), pytestconfig.getoption("image")],
                            env={**os.environ, "BLOB_ETH0": "tap0"}, stderr=subprocess.PIPE, text=True)
    try:
        time.sleep(2.5)  # its Ethernet thread waits for the link: past the watchdog's 1 s, and no hang (docs/watchdog.md)
        cable("up")
        assert someip.listen(3000, port=int(net["TESTER_PORT"])).messages, "telem does not send"
        yield
    finally:
        chip.send_signal(signal.SIGTERM)
        said = chip.communicate(timeout=5)[1]
    assert chip.returncode == 0 and "chip: reset" not in said, said
