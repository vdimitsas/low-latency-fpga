"""Test 6: a copy cut part way through.

A copy's first beats go out before its sequence number has arrived, because
they carry in_seq_valid low and cannot be compared. Once the beat with the
sequence number arrives, it and every later beat match the table and are
dropped. That leaves a partial copy at the output.

The packet after it must then pass normally, even though its own first beats
still carry the dead copy's seq.
"""

import cocotb

from dedup_egress_common import DedupEgressTB, empty_cycles, send_packet


@cocotb.test()
async def test_tail_dropped_once_seq_arrives(dut):
    """The copy's seq arrives on beat 2 of 5, and beats 2 to 4 are dropped."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x6060

    await send_packet(tb, seq=seq, beats=3, verdict="pass")
    await empty_cycles(tb)
    before = len(tb.delivered)

    await send_packet(tb, seq=seq, beats=5, data_base=0xC0,
                      seq_valid_from=2, stale_seq=seq)
    await empty_cycles(tb)

    cut = tb.delivered[before:]
    assert len(cut) == 2, f"{len(cut)} beats of the copy got out, expected 2"
    assert cut[0]["data"] == 0xC0, "the copy's first beat is missing"
    assert cut[1]["data"] == 0xC1, "the copy's second beat is missing"


@cocotb.test()
async def test_next_packet_is_unaffected(dut):
    """After the cut copy, the stream carries its next packet normally."""
    tb = DedupEgressTB(dut)
    await tb.start()

    dead = 0x6161
    alive = 0x6262

    await send_packet(tb, seq=dead, beats=3, verdict="pass")
    await send_packet(tb, seq=dead, beats=4, data_base=0xD0,
                      seq_valid_from=1, stale_seq=dead)
    await empty_cycles(tb)
    before = len(tb.delivered)

    await send_packet(tb, seq=alive, beats=4, data_base=0xE0,
                      seq_valid_from=2, stale_seq=dead)
    await empty_cycles(tb)

    after = tb.delivered[before:]
    assert len(after) == 4, f"{4 - len(after)} beats of the next packet dropped"
