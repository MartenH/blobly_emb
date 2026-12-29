#!/usr/bin/env python3
"""This example's image against vsomeip, the open-source SOME/IP stack (docs/someip.md, Interop).

    make deps-vsomeip                               # once, from the repo root
    make -C examples/host_someip interop            # about 10 s, exit 1 on a failed case

Each case runs in a network namespace of its own: Blobly's image on 127.0.0.2:30490, vsomeip on
127.0.0.1:30491 (the example's configured peer), a service discovery stand-in, and a capture of
the loopback interface. vsomeip runs with its default settings unless the case says otherwise.

Blobly has no service discovery (REQ-NET-017) and vsomeip neither sends nor delivers an event
without it, so the stand-in speaks it on Blobly's behalf: it offers Blobly's service, acknowledges
vsomeip's subscription, and subscribes Blobly's port to vsomeip's service. It carries no event.

The logs of each case stay in bin/interop/<case>/.
"""
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(os.path.dirname(HERE), 'bin')
SECONDS = 8  # one case, vsomeip's start and its discovery included

BLOBLY, VSOMEIP = '127.0.0.2', '127.0.0.1'
BLOBLY_PORT, VSOMEIP_PORT = 30490, 30491
SD_GROUP, SD_PORT = '224.224.224.245', 30500  # not 30490, vsomeip's default: Blobly has that one
SERVICE, BLOBLY_INSTANCE, VSOMEIP_INSTANCE, EVENTGROUP = 0x0100, 1, 2, 1
TELEM, EVENT, MIXED, ECHO, CMD, CMD_SAFE = 0x8001, 0x8002, 0x8003, 0x8004, 0x8010, 0x8011


# ---- vsomeip's configuration ------------------------------------------------------------------

def e2e(event, variant, data_id, data_bits, counter_bit, crc_bit):
    """AUTOSAR E2E Profile 1 on one event, as this example's ecu.toml lays it out."""
    return {'e2e_enabled': 'true', 'protected': [{
        'service_id': hex(SERVICE), 'event_id': hex(event), 'profile': 'P01', 'variant': variant,
        'crc_offset': str(crc_bit), 'counter_offset': str(counter_bit), 'data_id_mode': '0',
        'data_length': str(data_bits), 'data_id': hex(data_id)}]}


def check_telem(data_id):
    return e2e(TELEM, 'checker', data_id, data_bits=64, counter_bit=56, crc_bit=8)


def protect_cmd(data_id):
    return e2e(CMD_SAFE, 'protector', data_id, data_bits=16, counter_bit=8, crc_bit=2)


def vsomeip_config(role, protection):
    name = 'consumer' if role == 'consume' else 'provider'
    cfg = {
        'unicast': VSOMEIP, 'netmask': '255.0.0.0',
        'logging': {'level': 'info', 'console': 'true'},
        'applications': [{'name': name, 'id': '0x1111'}],
        'routing': name,
        'service-discovery': {
            'enable': 'true', 'multicast': SD_GROUP, 'port': str(SD_PORT), 'protocol': 'udp',
            'initial_delay_min': '10', 'initial_delay_max': '50', 'cyclic_offer_delay': '1000', 'ttl': '3'},
    }
    if role == 'consume':
        # the port it subscribes from, which is where Blobly's events go
        cfg['clients'] = [{'service': hex(SERVICE), 'instance': hex(BLOBLY_INSTANCE), 'unreliable': [VSOMEIP_PORT]}]
    else:
        cfg['services'] = [{'service': hex(SERVICE), 'instance': hex(VSOMEIP_INSTANCE), 'unreliable': str(VSOMEIP_PORT)}]
    if protection:
        cfg['e2e'] = protection
    return cfg


# ---- the service discovery stand-in -----------------------------------------------------------

class Discovery:
    TTL = 3

    def __init__(self):
        self.sessions = {'multicast': 0, 'unicast': 0}
        self.next_offer = 0.0
        self.uni = self._bound(BLOBLY)
        self.uni.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(BLOBLY))
        self.multi = self._bound(SD_GROUP)
        self.multi.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                              socket.inet_aton(SD_GROUP) + socket.inet_aton(BLOBLY))

    @staticmethod
    def _bound(ip):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((ip, SD_PORT))
        return s

    @staticmethod
    def _entry(kind, instance, major, ttl, low, options):
        return struct.pack('>BBBBHHII', kind, 0, 0, options << 4, SERVICE, instance, major << 24 | ttl, low)

    def _message(self, entry, with_endpoint, how):
        self.sessions[how] += 1
        option = struct.pack('>HBB4sBBH', 9, 4, 0, socket.inet_aton(BLOBLY), 0, 17, BLOBLY_PORT) if with_endpoint else b''
        body = struct.pack('>II', 0xC0000000, len(entry)) + entry + struct.pack('>I', len(option)) + option
        return struct.pack('>HHIHHBBBB', 0xFFFF, 0x8100, len(body) + 8, 0, self.sessions[how], 1, 1, 2, 0) + body

    def offer_when_due(self):
        if time.monotonic() >= self.next_offer:
            self.next_offer = time.monotonic() + 1
            offer = self._entry(1, BLOBLY_INSTANCE, 1, self.TTL, 0, 1)
            self.uni.sendto(self._message(offer, True, 'multicast'), (SD_GROUP, SD_PORT))

    def answer(self, sock):
        data, src = sock.recvfrom(2048)
        if src[0] == BLOBLY:
            return
        length = struct.unpack_from('>I', data, 20)[0]
        for at in range(24, 24 + length, 16):
            kind, _, _, _, _, instance, major_ttl, low = struct.unpack_from('>BBBBHHII', data, at)
            major, ttl = major_ttl >> 24, major_ttl & 0xFFFFFF
            if kind == 6 and instance == BLOBLY_INSTANCE:  # vsomeip subscribes: acknowledge it
                ack = self._entry(7, instance, major, ttl, low, 0)
                self.uni.sendto(self._message(ack, False, 'unicast'), src)
            if kind == 1 and instance == VSOMEIP_INSTANCE and ttl:  # vsomeip offers: subscribe Blobly's port
                sub = self._entry(6, instance, major, self.TTL, EVENTGROUP, 1)
                self.uni.sendto(self._message(sub, True, 'unicast'), src)


# ---- the capture ------------------------------------------------------------------------------

class Wire:
    """Every SOME/IP datagram between the two, as lists of (event, session, payload)."""

    def __init__(self):
        self.sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.htons(3))
        self.sock.bind(('lo', 0))
        self.from_blobly, self.from_vsomeip = [], []

    def read(self):
        ip, addr = self.sock.recvfrom(65535)
        if addr[2] == socket.PACKET_OUTGOING or ip[9] != socket.IPPROTO_UDP:  # loopback shows each packet twice
            return
        udp = ip[(ip[0] & 15) * 4:]
        src, dst = struct.unpack_from('>HH', udp)
        if (src, dst) == (BLOBLY_PORT, VSOMEIP_PORT):
            self.from_blobly.append(self._messages(udp[8:]))
        elif (src, dst) == (VSOMEIP_PORT, BLOBLY_PORT):
            self.from_vsomeip.append(self._messages(udp[8:]))

    @staticmethod
    def _messages(data):
        out = []
        while len(data) >= 16:
            _, event, length, _, session = struct.unpack_from('>HHIHH', data)
            out.append((event, session, data[16:8 + length]))
            data = data[8 + length:]
        return out


# ---- the cases --------------------------------------------------------------------------------

def blobly_to_vsomeip(crc_ok):
    def check(wire, lines):
        sent = [m for datagram in wire.from_blobly for m in datagram]
        got = [(int(w[1], 16), w[2] == '1', bytes.fromhex(w[3])) for w in lines if w[0] == 'EVENT']
        for event in (TELEM, EVENT, MIXED):
            on_wire = [p for e, _, p in sent if e == event]
            delivered = [p for e, _, p in got if e == event]
            assert len(delivered) >= 5, f'vsomeip delivered {len(delivered)} of event {event:#x}'
            # from the first one it delivered on, vsomeip delivers what Blobly sent, in order
            assert any(on_wire[i:i + len(delivered)] == delivered for i in range(len(on_wire))), \
                f'event {event:#x}: what vsomeip delivered is not what Blobly sent'
        crcs = {ok for e, ok, _ in got if e == TELEM}
        assert crcs == {crc_ok}, f'vsomeip judged the E2E CRC of {TELEM:#x} {crcs}, expected {crc_ok}'
        return f'{len(got)} events delivered, E2E judged {"right" if crc_ok else "wrong"}'
    return check


def vsomeip_to_blobly(expected, packed):
    def check(wire, lines):
        levels = [int(w[1]) for w in lines if w[0] == 'SENT']
        echoed = {p[0] for datagram in wire.from_blobly for e, _, p in datagram if e == ECHO}
        sent = [m for datagram in wire.from_vsomeip for m in datagram]
        # the wire is what the case is about: numbered sessions, and two events to a datagram
        assert sent and all(session for _, session, _ in sent), 'vsomeip sent no session numbers'
        if packed:
            assert any(len(d) > 1 for d in wire.from_vsomeip), 'vsomeip packed no events together'
        assert len(levels) >= 10, f'vsomeip sent {len(levels)} times'
        answered = [l for l in levels if expected(l) & 0xFF in echoed]
        # a level may pass between two activations of the app on a busy machine; most do not
        assert len(answered) * 2 > len(levels), \
            f'Blobly took {len(answered)} of {len(levels)} levels; its echoes: {sorted(echoed)}'
        return f'{len(answered)} of {len(levels)} levels echoed'
    return check


def refused(check, other):
    """The control: `check` holds, and none of the levels came back as `other` says."""
    def both(wire, lines):
        said = check(wire, lines)
        echoed = {p[0] for datagram in wire.from_blobly for e, _, p in datagram if e == ECHO}
        wrong = [int(w[1]) for w in lines if w[0] == 'SENT' and other(int(w[1])) & 0xFF in echoed]
        assert not wrong, f'Blobly took the protected event at levels {wrong}'
        return said
    return both


# The app echoes the plain level plus the protected one while that one's E2E verdict is ok.
def plain_only(level):
    return level


def plain_and_safe(level):
    return 2 * level


# name: (what is shown, peer arguments, vsomeip's E2E, the check)
CASES = {
    'consume': ('Blobly to vsomeip, E2E checked by vsomeip',
                ['consume'], check_telem(0x21), blobly_to_vsomeip(True)),
    'consume_control': ('  control: vsomeip checks for another data ID',
                        ['consume'], check_telem(0x2F), blobly_to_vsomeip(False)),
    'provide': ('vsomeip to Blobly, one event at a time',
                ['provide', 'plain'], None, vsomeip_to_blobly(plain_only, False)),
    'provide_packed': ('vsomeip to Blobly, two events to a datagram, one E2E-protected by vsomeip',
                       ['provide', 'both'], protect_cmd(0x22), vsomeip_to_blobly(plain_and_safe, True)),
    'provide_control': ('  control: vsomeip protects with another data ID',
                        ['provide', 'both'], protect_cmd(0x23),
                        refused(vsomeip_to_blobly(plain_only, True), plain_and_safe)),
}


def run_case(name):
    """One case, inside its namespace; what it found on stdout, an AssertionError if it failed."""
    _, (role, *args), protection, check = CASES[name]
    subprocess.run('ip link set lo multicast on && ip link set lo up && ip route add 224.0.0.0/4 dev lo',
                   shell=True, check=True)
    out = os.path.join(BIN, 'interop', name)
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    config = os.path.join(out, 'vsomeip.json')
    with open(config, 'w') as f:
        json.dump(vsomeip_config(role, protection), f, indent=1)
    wire, discovery = Wire(), Discovery()
    with open(os.path.join(out, 'blobly.log'), 'w') as blobly_log, open(os.path.join(out, 'vsomeip.log'), 'w') as peer_log:
        blobly = subprocess.Popen([os.path.join(BIN, 'app'), BLOBLY], stdout=blobly_log, stderr=subprocess.STDOUT)
        peer = subprocess.Popen([os.path.join(BIN, 'interop_peer'), role, str(SECONDS), *args], stdout=peer_log,
                                stderr=subprocess.STDOUT, cwd=out,
                                env={**os.environ, 'VSOMEIP_CONFIGURATION': config, 'VSOMEIP_BASE_PATH': out + '/'})
        try:
            deadline = time.monotonic() + SECONDS + 5
            while peer.poll() is None and time.monotonic() < deadline:
                discovery.offer_when_due()
                for sock in select.select([discovery.uni, discovery.multi, wire.sock], [], [], 0.1)[0]:
                    wire.read() if sock is wire.sock else discovery.answer(sock)
            assert peer.poll() == 0, f'the vsomeip application ended with {peer.poll()}'
            assert blobly.poll() is None, f'the Blobly image ended with {blobly.poll()}'
        finally:
            for p in (peer, blobly):
                if p.poll() is None:
                    p.kill()
                p.wait()
    with open(os.path.join(out, 'vsomeip.log')) as f:
        lines = [l.split() for l in f if l.startswith(('EVENT ', 'SENT '))]
    print(check(wire, lines))


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '--case':
        try:
            run_case(sys.argv[2])
        except AssertionError as e:
            sys.exit(str(e))
        return
    # a namespace needs root, or a system that lets a user make one
    unshare = ['unshare', '-n'] if os.geteuid() == 0 else ['unshare', '-rn']
    if subprocess.run([*unshare, 'true'], stderr=subprocess.DEVNULL).returncode:
        sys.exit('this test needs a network namespace for each case: run it as root')
    running = {name: subprocess.Popen([*unshare, sys.executable, os.path.abspath(__file__), '--case', name],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for name in CASES}
    failed = 0
    for name, p in running.items():
        out, err = p.communicate()
        failed += p.returncode != 0
        print(f'{"FAIL" if p.returncode else "ok  "} {CASES[name][0]}: {(err if p.returncode else out).strip()}')
    if failed:
        sys.exit(f'{failed} of {len(CASES)} cases failed; logs in {os.path.join(BIN, "interop")}')


if __name__ == '__main__':
    main()
