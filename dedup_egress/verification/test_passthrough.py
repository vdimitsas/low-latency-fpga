"""Tests 1 and 7: traffic that must not be touched.

1. Empty CPT. Every beat passes through.
7. The table holds sequence numbers, but no arriving seq matches any of them.
   Still nothing is dropped, which is what separates working comparison logic
   from logic that matches everything.

The tests check tb.delivered, the beats downstream actually took, after the
pipeline has emptied.
"""

import cocotb

from dedup_egress_common import DedupEgressTB, complete, empty_cycles, send_packet


@cocotb.test()
async def test_empty_cpt_passes_everything(dut):
    """1. Nothing has completed, so nothing may be dropped."""
    tb = DedupEgressTB(dut)
    await tb.start()

    seq = 0x1000
    await send_packet(tb, seq=seq, beats=4)
    await empty_cycles(tb)

    assert len(tb.delivered) == 4, f"{len(tb.delivered)} of 4 beats delivered"
    for i in range(4):
        b = tb.delivered[i]
        assert b["seq"] == seq, f"beat {i} carried {b['seq']:#x}"
        assert b["data"] == 0xA0 + i, f"beat {i} carried data {b['data']:#x}"

    assert tb.delivered[0]["sop"] == 1, "the first beat lost its SOP"
    assert tb.delivered[-1]["eop"] == 1, "the last beat lost its EOP"


@cocotb.test()
async def test_completions_that_never_match(dut):
    """7. A populated CPT must not drop unrelated sequence numbers."""
    tb = DedupEgressTB(dut)
    await tb.start()

    for seq in (0x10, 0x11, 0x12, 0x13):
        await complete(tb, seq)

    before = len(tb.delivered)

    # Every one of these differs from every table entry.
    for seq in (0x2000, 0x2001, 0x2002):
        await send_packet(tb, seq=seq, beats=3)
    await empty_cycles(tb)

    assert len(tb.delivered) - before == 9, (
        "a beat was dropped on a non-matching seq"
    )
