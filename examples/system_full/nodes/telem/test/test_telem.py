"""telem on the PC (`make linux`): the bench's suite for it, and what else its partners can see, the procedure call of
../bench_test.sh among it. About ten seconds."""
import socket
import struct
import subprocess
from pathlib import Path

import pytest
from blobly import SomeipMessage, e2e, someip

SERVICE, SHELL = 0x0100, 0x0001
TELEM, ECHO, CMD, POWER_STATUS = 0x8001, 0x8004, 0x8010, 0x8021
POWER_GROUP = ("239.77.0.1", 30490)


@pytest.fixture
def telem(net):
    return f"{net['TELEM_ADDR']}:{net['TELEM_PORT']}"


def echo(telem, level):
    """a new level to telem, and what it then tells of itself: (level, power mode)"""
    heard = someip.send(telem, SomeipMessage(SERVICE, CMD, bytes([level])), window_ms=300)
    return tuple([m for m in heard.messages if m.method == ECHO][-1].payload)


def test_the_benchs_suite(pytestconfig):
    """E2E on what telem receives"""
    suite = Path(__file__).parents[3] / "test" / "telem_e2e.lua"
    assert subprocess.run([pytestconfig.getoption("lua"), suite]).returncode == 0


def test_a_call_is_answered(telem):
    answer = someip.call(telem, SomeipMessage(SERVICE, SHELL, b"uptime"))
    assert (answer.type, answer.return_code, answer.payload[:3]) == ("response", 0, b"up ")
    assert len(someip.call(telem, SomeipMessage(SERVICE, SHELL, b"help")).payload) > 64  # more than a CAN-FD frame


def test_the_watchdog_judges_both_threads(telem):
    """`watch`: each thread's longest silence and its limit (docs/watchdog.md)"""
    table = someip.call(telem, SomeipMessage(SERVICE, SHELL, b"watch")).payload.decode()
    print(table)
    assert {name: int(limit) for name, _, limit in map(str.split, table.splitlines()[1:])} == {"app": 200, "eth": 1000}


def test_a_call_of_an_unknown_method_is_an_error(telem):
    answer = someip.call(telem, SomeipMessage(SERVICE, 0x0002, b"x"))
    assert (answer.type, answer.return_code, answer.method) == ("error", 3, 0x0002)


def test_its_event_goes_on_during_calls(telem):
    calls = [SomeipMessage(SERVICE, SHELL, b"ps") for _ in range(5)]
    heard = someip.send(telem, calls, window_ms=1500)
    assert sum(m.type == "response" for m in heard.messages) == len(calls)
    events = [m for m in heard.messages if m.method == TELEM]
    assert 4 <= len(events) <= 6  # one each 300 ms
    counters = [m.payload[7] for m in events]
    assert counters == [(counters[0] + i) % 15 for i in range(len(events))]
    assert all(m.payload[8] == e2e.p01_crc(m.payload, 0x21, 8, 7) for m in events)


def test_sysnodes_power_mode_through_the_group(telem, net):
    assert echo(telem, 7) == (7, 0)
    status = struct.pack("<IBIBBBH", 0, 0, 0, 0, 3, 0, 0)  # mode 3
    header = struct.pack(">HHIIBBBB", SERVICE, POWER_STATUS, 8 + len(status), 0, 1, 1, 2, 0)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sysnode:
        sysnode.bind((net["SYSNODE_ADDR"], int(net["SYSNODE_PORT"])))
        sysnode.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(net["SYSNODE_ADDR"]))
        sysnode.sendto(header + status, POWER_GROUP)
    assert echo(telem, 8) == (8, 3)
