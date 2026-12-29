"""The node on the PC (`make linux`): the bench's suite for it, and what else its peer can see, the procedure call of
../bench_test.sh among it. About ten seconds."""
import subprocess
from pathlib import Path

from blobly import SomeipMessage, e2e, someip

SERVICE, SHELL = 0x0100, 0x0001
TELEM, ECHO, CMD = 0x8001, 0x8004, 0x8010
NODE = "192.168.77.51:30490"


def test_a_level_comes_back():
    for level in 7, 8:
        heard = someip.send(NODE, SomeipMessage(SERVICE, CMD, bytes([level])), window_ms=300)
        assert [m for m in heard.messages if m.method == ECHO][-1].payload == bytes([level])


def test_the_benchs_suite(pytestconfig):
    """E2E on what the node receives"""
    suite = Path(__file__).parent / "e2e.lua"
    assert subprocess.run([pytestconfig.getoption("lua"), suite]).returncode == 0


def test_a_call_is_answered():
    answer = someip.call(NODE, SomeipMessage(SERVICE, SHELL, b"uptime"))
    assert (answer.type, answer.return_code, answer.payload[:3]) == ("response", 0, b"up ")
    assert len(someip.call(NODE, SomeipMessage(SERVICE, SHELL, b"help")).payload) > 64  # more than a CAN-FD frame


def test_the_watchdog_judges_both_threads():
    """`watch`: each thread's longest silence and its limit (docs/watchdog.md)"""
    table = someip.call(NODE, SomeipMessage(SERVICE, SHELL, b"watch")).payload.decode()
    print(table)
    assert {name: int(limit) for name, _, limit in map(str.split, table.splitlines()[1:])} == {"app": 200, "eth": 1000}


def test_a_call_of_an_unknown_method_is_an_error():
    answer = someip.call(NODE, SomeipMessage(SERVICE, 0x0002, b"x"))
    assert (answer.type, answer.return_code, answer.method) == ("error", 3, 0x0002)


def test_its_event_goes_on_during_calls():
    calls = [SomeipMessage(SERVICE, SHELL, b"ps") for _ in range(5)]
    heard = someip.send(NODE, calls, window_ms=1500)
    assert sum(m.type == "response" for m in heard.messages) == len(calls)
    events = [m for m in heard.messages if m.method == TELEM]
    assert 4 <= len(events) <= 6  # one each 300 ms
    counters = [m.payload[7] for m in events]
    assert counters == [(counters[0] + i) % 15 for i in range(len(events))]
    assert all(m.payload[8] == e2e.p01_crc(m.payload, 0x21, 8, 7) for m in events)
