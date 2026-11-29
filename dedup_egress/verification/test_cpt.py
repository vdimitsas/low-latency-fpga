"""Tests 5, 8, 9 and 13: the completed packets table.

A completion is a one beat packet that passes the check, so it writes one
entry. A probe is a one beat packet with no verdict, so it writes nothing and
only shows whether its seq is in the table.

5. A completion is visible to the next packet.
8. The table is circular: past CPT_DEPTH completions the oldest entry is
   overwritten.
9. Chained: fill, wrap, evict a known seq, then present that exact seq and
   watch it pass through. That is the limitation of a table with
   CPT_DEPTH entries, tested as intended behaviour.
13. A completion whose seq the table already holds is written again and takes
   the next slot.
"""

import cocotb

from dedup_egress_common import CPT_DEPTH, DedupEgressTB, complete, probe


@cocotb.test()
async def test_completion_is_written(dut):
    """5. A completed seq is in the table afterwards."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x1234
    await complete(tb, seq)

    delivered = await probe(tb, seq)
    assert not delivered, "the completion was not written to the CPT"


@cocotb.test()
async def test_write_pointer_advances(dut):
    """5b. Consecutive completions occupy distinct entries."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seqs = []
    for i in range(CPT_DEPTH):
        seqs.append(0x300 + i)

    for seq in seqs:
        await complete(tb, seq)

    # Every one of them must still be held: the table is exactly full.
    for seq in seqs:
        delivered = await probe(tb, seq)
        assert not delivered, (
            f"seq {seq:#x} was lost, the write pointer is not advancing cleanly"
        )


@cocotb.test()
async def test_table_wraps_and_evicts_oldest(dut):
    """8. One completion past full pushes the first entry out."""
    tb = DedupEgressTB(dut)
    await tb.start()

    first = 0x900
    seqs = []
    for i in range(CPT_DEPTH):
        seqs.append(first + i)

    for seq in seqs:
        await complete(tb, seq)

    # One more completion evicts `first`.
    evictor = 0x9FF
    await complete(tb, evictor)

    delivered = await probe(tb, first)
    assert delivered, "the oldest entry was not evicted on wrap"

    # Everything newer is still held.
    for seq in seqs[1:] + [evictor]:
        delivered = await probe(tb, seq)
        assert not delivered, (
            f"seq {seq:#x} should still be in the table after one eviction"
        )


@cocotb.test()
async def test_straggler_outside_the_window(dut):
    """9. A copy whose seq has aged out of the table passes through."""
    tb = DedupEgressTB(dut)
    await tb.start()

    straggler = 0xDEAD

    await complete(tb, straggler)

    for i in range(CPT_DEPTH):
        await complete(tb, 0xE000 + i)

    delivered = await probe(tb, straggler)
    assert delivered, (
        "expected the evicted straggler to pass through the table"
    )


@cocotb.test()
async def test_repeated_completion_takes_a_slot(dut):
    """13. The same seq completing twice occupies two entries.

    The second copy is dropped, but it still passes the check, so it writes
    again and pushes out whatever was in the next slot.
    """
    tb = DedupEgressTB(dut)
    await tb.start()

    seqs = []
    for i in range(CPT_DEPTH):
        seqs.append(0xB00 + i)

    for seq in seqs:
        await complete(tb, seq)

    # Complete the newest entry again. The table is full, so this takes the
    # slot the oldest entry is in.
    await complete(tb, seqs[-1])

    delivered = await probe(tb, seqs[0])
    assert delivered, "the repeat did not take a slot, so the oldest survived"

    delivered = await probe(tb, seqs[-1])
    assert not delivered, "the repeated seq is not in the table"
