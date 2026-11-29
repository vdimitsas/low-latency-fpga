"""Test 10: flow control.

in_ready is ~skid_valid, a flop, so upstream sees it one cycle late. While
the register is full and out_ready is low, one more beat can still arrive,
and the skid buffer holds it. in_ready then falls until downstream takes the
register's beat and the skid beat moves up.

A dropped beat holds the register until out_ready is high, the same as a beat
that passes.
"""

import cocotb

from dedup_egress_common import (
    CPT_DEPTH,
    DedupEgressTB,
    complete,
    empty_cycles,
    probe,
    send_packet,
)


@cocotb.test()
async def test_empty_stage_always_accepts(dut):
    """Nothing held, downstream closed: the first two beats are still taken."""
    tb = DedupEgressTB(dut)
    await tb.start()

    tb.out_ready = 0
    got = await tb.step()
    assert got["in_ready"] == 1, "an empty stage refused a beat"

    # the first beat goes into the register
    tb.out_ready = 0
    tb.present(seq=0x5000, sop=1)
    got = await tb.step()
    assert got["in_ready"] == 1, "in_ready fell with only the register full"

    # the second goes into the skid buffer, and in_ready falls
    tb.out_ready = 0
    tb.present(seq=0x5000, data=1)
    got = await tb.step()
    assert got["in_ready"] == 0, "in_ready stayed high with the skid full"


@cocotb.test()
async def test_skid_holds_and_releases(dut):
    """A long stall in the middle of a packet loses and repeats nothing."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x5A5A
    beats = 6
    in_ready = 1
    i = 0
    cycle = 0

    while i < beats:
        # downstream closed for cycles 2 to 7
        if 2 <= cycle < 8:
            tb.out_ready = 0
        else:
            tb.out_ready = 1

        tb.present(
            seq=seq,
            data=0xB0 + i,
            sop=1 if i == 0 else 0,
            eop=1 if i == beats - 1 else 0,
        )
        got = await tb.step()
        cycle += 1

        if in_ready:
            i += 1
        in_ready = got["in_ready"]

    tb.out_ready = 1
    await empty_cycles(tb)

    assert len(tb.delivered) == beats, (
        f"{len(tb.delivered)} of {beats} beats delivered"
    )
    for i in range(beats):
        assert tb.delivered[i]["data"] == 0xB0 + i, (
            f"beat {i} out of order or repeated"
        )


@cocotb.test()
async def test_dropped_beat_waits_for_out_ready(dut):
    """A dropped beat in the register still waits for out_ready."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0xAB
    await complete(tb, seq)

    # the copy loads into the register and will be dropped
    tb.out_ready = 0
    tb.present(seq=seq, sop=1)
    await tb.step()

    # the next beat goes into the skid buffer behind it
    tb.out_ready = 0
    tb.present(seq=0xCD, sop=1, eop=1)
    got = await tb.step()
    assert got["out_valid"] == 0, "the duplicate should have been dropped"
    assert got["in_ready"] == 0, "the dropped beat did not hold the register"

    tb.out_ready = 1
    await empty_cycles(tb)
    assert tb.delivered[-1]["seq"] == 0xCD, "the beat behind it was lost"


@cocotb.test()
async def test_packet_survives_backpressure(dut):
    """A whole packet gets through with downstream open every other cycle."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x7A7A
    beats = 4
    in_ready = 1
    i = 0
    cycle = 0

    while i < beats:
        tb.out_ready = cycle % 2
        tb.present(
            seq=seq,
            data=0xB0 + i,
            sop=1 if i == 0 else 0,
            eop=1 if i == beats - 1 else 0,
        )
        got = await tb.step()
        cycle += 1

        if in_ready:
            i += 1
        in_ready = got["in_ready"]

    tb.out_ready = 1
    await empty_cycles(tb)

    assert len(tb.delivered) == beats, "a beat was lost under backpressure"
    for i in range(beats):
        assert tb.delivered[i]["seq"] == seq, f"beat {i} carried the wrong seq"


@cocotb.test()
async def test_stalled_last_beat_completes_once(dut):
    """A passing last beat held through a stall writes and reports once.

    The table is filled to one short of full first. If the stalled packet
    wrote more than one entry, the oldest entry would be pushed out.
    """
    tb = DedupEgressTB(dut)
    await tb.start()

    seqs = []
    for i in range(CPT_DEPTH - 1):
        seqs.append(0xC00 + i)
    for seq in seqs:
        await complete(tb, seq)

    tb.cmpl_events = []
    stalled = 0xCFF

    # two beats: the first loads, the last waits in the skid buffer
    tb.out_ready = 0
    await send_packet(tb, seq=stalled, beats=2, verdict="pass")
    for _ in range(5):
        tb.out_ready = 0
        await tb.step()

    tb.out_ready = 1
    await empty_cycles(tb)

    assert tb.cmpl_events == [stalled], (
        f"completions {tb.cmpl_events}, expected exactly one"
    )

    delivered = await probe(tb, seqs[0])
    assert not delivered, "the stalled packet wrote more than one entry"
