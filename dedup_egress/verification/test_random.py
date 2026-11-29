"""Test 12: constrained random against the golden model.

Every cycle the model in dedup_egress_common predicts the outputs from the
same stimulus the DUT sees, and DedupEgressTB.step checks them, before the
clock edge and after it. This test therefore only has to generate traffic
worth checking.

The traffic follows the rules of the real stream:

  upstream holds a beat until in_ready takes it
  a packet's first beats carry the previous packet's seq with in_seq_valid
  low, then its own seq with in_seq_valid high
  the last beat carries CHECKSUM's verdict on acc_sum_valid
  an empty cycle has in_valid low and random values on every other input

Sequence numbers are drawn from a small pool so that copies collide with
completed entries often. This is also the only test that drives back to back
beats at full rate under random backpressure.
"""

import random

import cocotb

from dedup_egress_common import (
    BYTE_CNT_MAX,
    DedupEgressTB,
    empty_cycles,
    failing_sum,
    passing_sum,
)

CYCLES = 3000


class Stream:
    """Builds the beats of one packet after another."""

    def __init__(self, rnd, pool, start_prob):
        self.rnd = rnd
        self.pool = pool
        self.start_prob = start_prob
        self.prev_seq = 0
        self.seq = 0
        self.beats = 0
        self.i = 0
        self.seq_valid_from = 0
        self.in_packet = False

    def next_beat(self):
        """The next beat to offer, or None for an empty cycle."""
        rnd = self.rnd

        if not self.in_packet:
            if rnd.random() >= self.start_prob:
                return None
            self.prev_seq = self.seq
            self.seq = rnd.randrange(self.pool)
            self.beats = rnd.randint(1, 6)
            self.seq_valid_from = rnd.randint(0, min(2, self.beats - 1))
            self.i = 0
            self.in_packet = True

        last = self.i == self.beats - 1

        if self.i < self.seq_valid_from:
            seq = self.prev_seq
            seq_valid = 0
        else:
            seq = self.seq
            seq_valid = 1

        beat = {
            "seq": seq,
            "data": rnd.getrandbits(16),
            "sop": 1 if self.i == 0 else 0,
            "eop": 1 if last else 0,
            "seq_valid": seq_valid,
            "byte_cnt": rnd.randint(0, BYTE_CNT_MAX) if last else None,
            "acc_sum_valid": 0,
            "acc_sum": rnd.getrandbits(26),
            "skip_checksum_check": 0,
        }

        if last:
            beat["acc_sum_valid"] = 1
            pick = rnd.random()
            if pick < 0.7:
                beat["acc_sum"] = passing_sum(rnd)
            elif pick < 0.9:
                beat["acc_sum"] = failing_sum(rnd)
            else:
                beat["acc_sum"] = failing_sum(rnd)
                beat["skip_checksum_check"] = 1
            self.in_packet = False

        self.i += 1
        return beat


async def run(dut, seed, pool, start_prob, stall_prob, cycles):
    tb = DedupEgressTB(dut)
    await tb.start()

    rnd = random.Random(seed)
    stream = Stream(rnd, pool, start_prob)

    pending = None
    in_ready = 1

    for _ in range(cycles):
        if rnd.random() < stall_prob:
            tb.out_ready = 0
        else:
            tb.out_ready = 1

        if pending is None:
            pending = stream.next_beat()

        if pending is not None:
            tb.present(**pending)
        else:
            # an empty cycle still carries random values on the other wires,
            # with a total that passes half the time and fails otherwise
            if rnd.random() < 0.5:
                noise_sum = passing_sum(rnd)
            else:
                noise_sum = failing_sum(rnd)
            tb.present(
                seq=rnd.getrandbits(32),
                data=rnd.getrandbits(16),
                sop=rnd.randint(0, 1),
                eop=rnd.randint(0, 1),
                seq_valid=rnd.randint(0, 1),
                byte_cnt=rnd.randint(0, BYTE_CNT_MAX),
                acc_sum_valid=rnd.randint(0, 1),
                acc_sum=noise_sum,
                skip_checksum_check=rnd.randint(0, 1),
            )
            tb.in_valid = 0

        got = await tb.step()

        # the beat was taken if in_ready was high during this cycle
        if pending is not None and in_ready:
            pending = None
        in_ready = got["in_ready"]

    # finish the beat still waiting, then let everything out
    while pending is not None:
        tb.out_ready = 1
        tb.present(**pending)
        got = await tb.step()
        if in_ready:
            pending = None
        in_ready = got["in_ready"]

    tb.out_ready = 1
    await empty_cycles(tb)

    dut._log.info(
        f"delivered {len(tb.delivered)} beats, "
        f"{len(tb.cmpl_events)} completions, {len(tb.fail_events)} fails"
    )


@cocotb.test()
async def test_constrained_random(dut):
    await run(dut, seed=0xD3D0, pool=64, start_prob=0.55, stall_prob=0.15,
              cycles=CYCLES)


@cocotb.test()
async def test_constrained_random_heavy_duplicates(dut):
    """A tiny seq pool, so almost every packet is a copy."""
    await run(dut, seed=0xBEEF, pool=6, start_prob=0.7, stall_prob=0.1,
              cycles=CYCLES // 2)


@cocotb.test()
async def test_constrained_random_heavy_backpressure(dut):
    """Downstream closed most of the time, so the skid buffer works hard."""
    await run(dut, seed=0x5C1D, pool=16, start_prob=0.9, stall_prob=0.6,
              cycles=CYCLES // 2)
