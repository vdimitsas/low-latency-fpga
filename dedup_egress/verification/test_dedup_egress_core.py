"""Tests 2, 3 and 4: the checksum verdict and the drop decision.

2. A packet that passes goes into the table, and a later copy is dropped.
3. A copy right behind the packet that passed, with no gap, is dropped too.
   The table is written as the last beat loads, so the next beat already
   compares against the new entry.
4. A packet that fails is reported on fail_valid and stays out of the table,
   so a later copy still passes. A skipped check counts as a pass.

Also covered: beats sent before the sequence number has arrived carry the
previous packet's seq with in_seq_valid low, and must never be compared.
"""

import cocotb

from dedup_egress_common import DedupEgressTB, empty_cycles, send_packet


@cocotb.test()
async def test_later_copy_is_dropped(dut):
    """2. The first copy passes and completes, the next copy is dropped."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x4321

    await send_packet(tb, seq=seq, beats=3, verdict="pass")
    await empty_cycles(tb)
    assert len(tb.delivered) == 3, "the first copy did not get through"
    assert tb.cmpl_events == [seq], f"completions {tb.cmpl_events}"

    await send_packet(tb, seq=seq, beats=3, verdict="pass")
    await empty_cycles(tb)
    assert len(tb.delivered) == 3, "a beat of the duplicate was forwarded"


@cocotb.test()
async def test_copy_right_behind_is_dropped(dut):
    """3. The copy follows the passing packet with no gap at all."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x5555

    await send_packet(tb, seq=seq, beats=3, verdict="pass")
    await send_packet(tb, seq=seq, beats=3)
    await empty_cycles(tb)

    assert len(tb.delivered) == 3, (
        "the copy right behind its twin was not dropped"
    )


@cocotb.test()
async def test_failed_packet_is_not_recorded(dut):
    """4. A fail is reported, and the next copy is not dropped."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x0A0A

    await send_packet(tb, seq=seq, beats=3, verdict="fail")
    await empty_cycles(tb)
    assert len(tb.delivered) == 3, "a failing packet was dropped here"
    assert tb.fail_events == [seq], f"fails {tb.fail_events}"
    assert tb.cmpl_events == [], f"completions {tb.cmpl_events}"

    await send_packet(tb, seq=seq, beats=3, verdict="pass")
    await empty_cycles(tb)
    assert len(tb.delivered) == 6, "the copy after a fail was dropped"
    assert tb.cmpl_events == [seq], f"completions {tb.cmpl_events}"


@cocotb.test()
async def test_skipped_check_passes(dut):
    """4b. skip_checksum_check passes a total that would otherwise fail."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x0B0B

    await send_packet(tb, seq=seq, beats=2, verdict="skip")
    await empty_cycles(tb)
    assert tb.cmpl_events == [seq], f"completions {tb.cmpl_events}"
    assert tb.fail_events == [], f"fails {tb.fail_events}"

    await send_packet(tb, seq=seq, beats=2)
    await empty_cycles(tb)
    assert len(tb.delivered) == 2, "the copy after a skipped check passed"


@cocotb.test()
async def test_unrelated_seq_survives(dut):
    """A completed seq must not drop a beat carrying a different seq."""
    tb = DedupEgressTB(dut)
    await tb.start()

    await send_packet(tb, seq=0x0D0D, beats=2, verdict="pass")
    await send_packet(tb, seq=0x0C0C, beats=2)
    await empty_cycles(tb)

    assert len(tb.delivered) == 4, "a non-matching beat was dropped"


@cocotb.test()
async def test_beats_before_seq_valid_are_not_compared(dut):
    """The next packet's first beats carry the old seq with seq_valid low.

    The old seq has just passed and is in the table, so without the
    in_seq_valid qualification these beats would be dropped.
    """
    tb = DedupEgressTB(dut)
    await tb.start()

    old = 0x7000
    new = 0x7001

    await send_packet(tb, seq=old, beats=3, verdict="pass")
    await send_packet(tb, seq=new, beats=4, seq_valid_from=2, stale_seq=old)
    await empty_cycles(tb)

    assert len(tb.delivered) == 7, (
        f"{7 - len(tb.delivered)} beats of the next packet were dropped"
    )
