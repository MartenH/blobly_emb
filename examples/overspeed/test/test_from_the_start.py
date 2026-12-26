"""What the node sends, from its first frame on. Each test has a node that has just started, which the Lua suites do not:
theirs is up before the first of them runs."""
import itertools
import statistics

import blobly

NEVER_RECEIVED, OK, TIMEOUT = 0, 1, 2  # sig.RxStatus, which BrakeMonitor reports in BrakeReport


def heard(can, message, ms, meanwhile=lambda: None):
    """Every `message` in the `ms` after its next one, as (when, its signals). `meanwhile` is called every 10 ms."""
    frames = [can.expect(message)]
    while (now := blobly.now_ms()) < frames[0].t_ms + ms:
        meanwhile()
        while (left := now + 10 - blobly.now_ms()) > 0:
            frame = can.recv(max(1, int(left)))
            if frame and frame.id == message.id:
                frames.append(frame)
    return [(f.t_ms, can.decode(f)) for f in frames]


def gaps(frames):
    return [after - before for (before, _), (after, _) in itertools.pairwise(frames)]


# @verifies REQ-COM-008
def test_a_signal_says_it_was_never_received_until_its_deadline(node, can1):
    reports = heard(can1, can1.messages.BrakeReport, 700)
    codes = [signals["BrakeRxStatus"] for _, signals in reports]
    assert codes == sorted(codes) and set(codes) == {NEVER_RECEIVED, TIMEOUT}
    silent = next(t for t, signals in reports if signals["BrakeRxStatus"] == TIMEOUT) - reports[0][0]
    assert 250 <= silent <= 450  # BrakeStatus's 300 ms, which run from the start, and up to a report's cycle
    can1.messages.BrakeStatus.send(BrakePressure=100)
    can1.expect_signal("BrakeReport", "BrakeRxStatus", OK, 200)


# @verifies SYS-REQ-COMMS-001
def test_a_frame_that_does_not_change_goes_out_every_cycle(node, can1):
    lamps = heard(can1, can1.messages.LampFrame, 1000)
    assert {signals["WarnLamp"] for _, signals in lamps} == {0}
    assert 95 <= statistics.mean(gaps(lamps)) <= 120  # cycle_ms = 100, looked at every 10 ms


def test_a_change_goes_out_at_once_but_not_before_the_minimum_delay(node, can1):
    """The lamp has to change every 10 ms, and LampFrame's min_delay_ms is 20."""
    revs = itertools.cycle([5000, 0])
    lamps = heard(can1, can1.messages.LampFrame, 1000, lambda: can1.messages.Powertrain.send(EngineSpeed=next(revs)))
    assert len(lamps) > 15  # about 35, and its cycle alone sends 11
    assert sum(gap < 15 for gap in gaps(lamps)) <= 2  # two late frames of a busy PC
    for (_, was), (_, now), gap in zip(lamps, lamps[1:], gaps(lamps)):
        assert now["WarnLamp"] != was["WarnLamp"] or gap >= 95, "sent early, and with nothing new"
