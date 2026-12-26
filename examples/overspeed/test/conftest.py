"""The node under test, `bin/app`, started by each test that asks for it, on the bus the project's channel is on."""
import subprocess
from pathlib import Path

import pytest

pytest_plugins = ["blobly.pytest_plugin"]

APP = Path(__file__).parent.parent / "bin" / "app"


@pytest.fixture
def node(can1):  # can1 first: the tester is on the bus before the node, and hears its first frame
    assert APP.exists(), "build the example first: make all"
    process = subprocess.Popen([APP, can1.iface], stdout=subprocess.DEVNULL)
    yield process
    ended = process.poll()
    process.kill()
    process.wait()
    assert ended is None, f"the node ended on its own ({ended})"
