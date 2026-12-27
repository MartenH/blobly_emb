"""The node checked over its Ethernet and its CAN bus (`make test`, which gives this program a network of its own). The
PC's own TCP/IP is the peer, over a TAP interface, and Blobly Net the tester. In order: a test leaves the node as the
next one finds it. About half a minute."""
import re
import socket
import struct
import subprocess
import time

import blobly
import pytest
from blobly import SomeipMessage, someip

NODE, VIN = "10.77.0.50", "BLOBLYLINUXETH001"
SERVICE, PORT = 0x0100, 30490  # the node's peer is port 30491, Blobly Net's own
SPEED_EVENT, WAVE_OUT, LIMIT_EVENT, WAVE_IN = 0x8001, 0x8002, 0x8010, 0x8011
SPEED_GROUP, LIMIT_GROUP = "239.77.1.1", "239.77.1.2"


def speed(can, kph):
    """a speed to the node on CAN; the warning that comes back"""
    can.send(0x200, struct.pack("<II", kph, 0))
    for _ in range(3):  # sent every 100 ms: one was on its way
        warning = can.expect(0x100)
    return warning[0]


def speed_event():
    """what the node tells its group: (kph, limit, over)"""
    heard = someip.listen(350, port=PORT, group=SPEED_GROUP)
    events = [m for m in heard.messages if (m.service, m.method) == (SERVICE, SPEED_EVENT)]
    assert events and not heard.malformed
    return struct.unpack("<IIB", events[-1].payload)


def limit(kph, port=30491):
    someip.send(f"{LIMIT_GROUP}:{PORT}", SomeipMessage(SERVICE, LIMIT_EVENT, struct.pack("<I", kph)), port=port, window_ms=50)


def ping(*args):
    return subprocess.run(["ping", "-q", *args, NODE], capture_output=True, text=True).stdout


def test_it_starts_and_announces_itself(node):
    node.can.expect(0x7E0, 5)  # its CPU load
    assert [(a.vin, a.logical_address) for a in node.announced] == [(VIN, 0x07A0)] * 3


@pytest.mark.parametrize("size", [56, 1472])  # 1472: a full frame, 1,500 bytes of IP
def test_ping(node, size):
    out = ping("-f", "-c", "2000", "-s", str(size))
    assert re.search(r"2000 received", out), out
    print(out.splitlines()[-1])


def test_from_can_to_a_multicast_group(can):
    assert speed(can, 130) == 1
    assert speed_event() == (130, 120, 1)


def test_an_event_to_a_group_the_node_joined(can):
    limit(140)
    assert speed_event() == (130, 140, 0)
    assert speed(can, 130) == 0
    limit(50, port=30492)  # not the peer's port
    assert speed_event() == (130, 140, 0)


def test_events_of_1400_bytes(node):
    for i in range(20):
        wave = [(i * 1000003 + n * 7919) & 0xFFFFFFFE for n in range(350)]
        heard = someip.send(f"{NODE}:{PORT}", SomeipMessage(SERVICE, WAVE_IN, struct.pack("<350I", *wave)), window_ms=100)
        assert [struct.unpack("<350I", m.payload) for m in heard.messages if m.method == WAVE_OUT] == [tuple(n + 1 for n in wave)]


def test_doip_identification(node, doip):
    who = doip.discover()
    assert (who.vin, who.logical_address) == (VIN, 0x07A0)


def test_a_tester_that_goes_during_the_handshake(node):
    """it leaves the node its network: the next one connects"""
    for _ in range(3):
        with socket.socket() as gone:
            gone.setblocking(False)
            gone.connect_ex((NODE, 13400))  # closed before the answer, which the PC then resets
        time.sleep(0.2)
    with socket.create_connection((NODE, 13400), 3):
        pass
    assert "1 received" in ping("-c", "1", "-w", "2")


def test_one_diagnostic_server_on_both_buses(can, diag):
    assert diag.read_did(0xF190) == VIN.encode()
    diag.session(0x03)
    assert can.uds(0x22, 0xF1, 0x86) == b"\x62\xf1\x86\x03"


def test_a_reset_needs_the_unlock_and_the_node_comes_back(node, can, diag):
    diag.session(0x03)
    with pytest.raises(blobly.NegativeResponse) as refused:
        diag.reset()
    assert refused.value.nrc == 0x33
    diag.security_access(0x01)
    assert can.uds(0x11, 0x01) == b"\x7f\x11\x33"  # the tester on CAN did not unlock
    diag.reset()
    assert {a.vin for a in node.announcements()} == {VIN}
    with pytest.raises(blobly.ConnectionLost):
        diag.tester_present()
    assert diag.read_did(0xF190) == VIN.encode()
    assert diag.read_did(0x0121) == bytes(28)  # no crash before this start
    assert diag.read_did(0x0122) == bytes(8)  # and no frame lost on can0, nor the bus


def test_the_cable_out_and_in(can):
    subprocess.run(["ip", "link", "set", "tap0", "down"], check=True)
    time.sleep(2.5)
    assert speed(can, 200) == 1  # the node runs on
    subprocess.run(["ip", "link", "set", "tap0", "up"], check=True)
    subprocess.run(["ip", "route", "add", "224.0.0.0/4", "dev", "tap0"], check=True)  # it went with the link
    assert "1 received" in ping("-c", "1", "-w", "5")
    assert speed_event() == (200, 120, 1)


def test_a_wrong_key_is_remembered_without_power(node, diag):
    diag.session(0x03)
    with pytest.raises(blobly.NegativeResponse) as refused:
        diag.security_access(0x01, lambda seed: seed)
    assert refused.value.nrc == 0x35
    node.off()
    node.on()
    with pytest.raises(blobly.ConnectionLost):
        diag.tester_present()
    diag.session(0x03)
    with pytest.raises(blobly.NegativeResponse) as refused:
        diag.security_access(0x01)
    assert refused.value.nrc == 0x37  # a start with a wrong key counted begins with the lockout
