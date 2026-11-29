"""Shared helpers for the dedup_egress testbenches.

The DUT is dedup_egress itself. There is no wrapper file. dedup_egress has no
packed two dimensional ports, so cocotb drives it directly.

dedup_egress has a skid buffer in front of one register stage. A beat that
arrives while the register is full and out_ready is low waits in the skid
buffer. The table compare and the checksum verdict are taken from the selected
beat, the skid beat or the input beat, as it loads into the register.

step reads the DUT twice. Before the clock edge, with this cycle's inputs on
the wires, it reads what downstream takes at that edge: the output beat when
out_ready is high, cmpl_valid and fail_valid. After the edge it reads the
registered outputs, and in_ready for the cycle that has just started.

The sequence number arrives on in_seq with in_seq_valid, put there by
DEDUP_INGRESS_SUM. in_seq_valid is low on the beats before the packet's sequence
number has arrived, and in_seq still holds the previous packet's number there.

The checksum total arrives on acc_sum with acc_sum_valid, on the last beat of
the packet. The model checks it with the full ones' complement fold, so the
compare in the RTL is checked against an independent reference.
"""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import NextTimeStep, ReadOnly, RisingEdge

# Must match the parameters the DUT is elaborated with.
DATA_W = int(os.environ.get("DATA_W", 64))
SEQ_W = int(os.environ.get("SEQ_W", 32))
CPT_DEPTH = int(os.environ.get("CPT_DEPTH", 8))

CLK_PERIOD_NS = 10

SEQ_MASK = (1 << SEQ_W) - 1
DATA_MASK = (1 << DATA_W) - 1
ACC_SUM_MASK = (1 << 26) - 1

BYTES_PER_BEAT = DATA_W // 8
BYTE_CNT_W = (BYTES_PER_BEAT - 1).bit_length()
BYTE_CNT_MAX = BYTES_PER_BEAT - 1

# The largest total CHECKSUM can hand over: 746 words of 0xFFFF.
ACC_SUM_MAX = 746 * 0xFFFF


def fold_passes(acc_sum):
    """Fold the 26-bit total twice and compare it with 0xFFFF."""
    s = (acc_sum & 0xFFFF) + (acc_sum >> 16)
    s = (s & 0xFFFF) + (s >> 16)
    return (s & 0xFFFF) == 0xFFFF


def passing_sum(rnd):
    """A total that passes the check, with a random high part."""
    high = rnd.randint(0, ACC_SUM_MAX >> 16)
    low = (~high) & 0xFFFF
    value = (high << 16) | low
    assert fold_passes(value)
    return value


def failing_sum(rnd):
    """A total that fails the check."""
    while True:
        value = rnd.randint(0, ACC_SUM_MAX)
        if not fold_passes(value):
            return value


class GoldenDedupEgress:
    """Reference model of dedup_egress, cycle accurate.

    Call `drive` with this cycle's inputs. `before_edge` returns what
    downstream sees during this cycle. `evaluate` moves the state across the
    clock edge and returns the outputs after it.

    State held across the edge:

      skid_*                               the skid buffer
      cpt_seq, cpt_occupied, cpt_wr_ptr    the completed packets table
      valid_q and the rest of the *_q      the boundary register
    """

    def __init__(self, cpt_depth=CPT_DEPTH):
        self.cpt_depth = cpt_depth
        self.reset()

    def reset(self):
        # this cycle's inputs, put here by drive
        self.in_valid = 0
        self.in_beat = self._empty_beat()
        self.out_ready = 0

        self.skid_valid = 0
        self.skid_beat = self._empty_beat()

        self.cpt_seq = [0] * self.cpt_depth
        self.cpt_occupied = [0] * self.cpt_depth
        self.cpt_wr_ptr = 0

        self.valid_q = 0
        self.beat_q = self._empty_beat()
        self.cpt_match_q = 0
        self.cmpl_valid_q = 0
        self.fail_valid_q = 0

    def _empty_beat(self):
        return {
            "data": 0,
            "seq": 0,
            "seq_valid": 0,
            "sop": 0,
            "eop": 0,
            "byte_cnt": 0,
            "skip_checksum_check": 0,
            "acc_sum_valid": 0,
            "acc_sum": 0,
        }

    def drive(self, in_valid, beat, out_ready):
        """Put this cycle's inputs on the model, the way wires hold them."""
        self.in_valid = in_valid
        self.in_beat = dict(beat)
        self.out_ready = out_ready

    def _drop(self):
        if self.valid_q and self.cpt_match_q:
            return 1
        return 0

    def before_edge(self):
        """What downstream sees during this cycle."""
        if self.valid_q and not self._drop():
            out_valid = 1
        else:
            out_valid = 0

        if self.cmpl_valid_q and self.out_ready:
            cmpl_valid = 1
        else:
            cmpl_valid = 0

        if self.fail_valid_q and self.out_ready:
            fail_valid = 1
        else:
            fail_valid = 0

        return {
            "out_valid": out_valid,
            "cmpl_valid": cmpl_valid,
            "cmpl_seq": self.beat_q["seq"],
            "fail_valid": fail_valid,
            "fail_seq": self.beat_q["seq"],
        }

    def evaluate(self):
        """Move across the clock edge, then report the outputs after it.

        Everything is decided from the state and the inputs before the edge,
        then the table, the boundary register and the skid buffer load.
        """
        if self.skid_valid:
            in_ready = 0
        else:
            in_ready = 1

        accepted = self.in_valid and in_ready

        # the register can load when it is empty or downstream takes its beat
        if (not self.valid_q) or self.out_ready:
            boundary_ready = 1
        else:
            boundary_ready = 0

        # the beat presented to the register: the skid beat first
        if self.skid_valid:
            sel_valid = 1
            sel = self.skid_beat
        else:
            sel_valid = 1 if accepted else 0
            sel = self.in_beat

        # checksum verdict on the selected beat
        passed = 0
        failed = 0
        if sel["acc_sum_valid"]:
            if sel["skip_checksum_check"] or fold_passes(sel["acc_sum"]):
                passed = 1
            else:
                failed = 1

        # table compare, against the table before this edge's write
        cpt_match = 0
        if sel["seq_valid"]:
            for e in range(self.cpt_depth):
                if self.cpt_occupied[e] and self.cpt_seq[e] == sel["seq"]:
                    cpt_match = 1

        # completed packets table, written once as the beat loads
        if sel_valid and boundary_ready and passed:
            self.cpt_seq[self.cpt_wr_ptr] = sel["seq"]
            self.cpt_occupied[self.cpt_wr_ptr] = 1
            self.cpt_wr_ptr = (self.cpt_wr_ptr + 1) % self.cpt_depth

        # skid buffer: catches an accepted beat the register cannot take, and
        # hands its beat over when the register loads
        new_skid_valid = self.skid_valid
        new_skid_beat = self.skid_beat
        if accepted and not boundary_ready:
            new_skid_valid = 1
            new_skid_beat = dict(self.in_beat)
        elif self.skid_valid and boundary_ready:
            new_skid_valid = 0

        # boundary register
        if boundary_ready:
            self.valid_q = sel_valid
            self.beat_q = dict(sel)
            self.cpt_match_q = cpt_match
            self.cmpl_valid_q = 1 if (sel_valid and passed) else 0
            self.fail_valid_q = 1 if (sel_valid and failed) else 0

        self.skid_valid = new_skid_valid
        self.skid_beat = new_skid_beat

        if self.valid_q and not self._drop():
            out_valid = 1
        else:
            out_valid = 0

        if self.skid_valid:
            in_ready_after = 0
        else:
            in_ready_after = 1

        return {
            "in_ready": in_ready_after,
            "out_valid": out_valid,
            "out_data": self.beat_q["data"],
            "out_seq": self.beat_q["seq"],
            "out_seq_valid": self.beat_q["seq_valid"],
            "out_sop": self.beat_q["sop"],
            "out_eop": self.beat_q["eop"],
            "out_byte_cnt": self.beat_q["byte_cnt"],
        }


class DedupEgressTB:
    """Drives dedup_egress one cycle at a time.

    delivered     beats downstream took, in order
    cmpl_events   cmpl_seq of every cycle cmpl_valid was high
    fail_events   fail_seq of every cycle fail_valid was high
    """

    def __init__(self, dut):
        self.dut = dut
        self.golden = GoldenDedupEgress()
        self.delivered = []
        self.cmpl_events = []
        self.fail_events = []
        self.out_ready = 1
        self.clear()

    def clear(self):
        self.in_valid = 0
        self.beat = self.golden._empty_beat()
        self.beat["seq_valid"] = 1
        self.beat["byte_cnt"] = BYTE_CNT_MAX

    def present(self, seq, data=0, sop=0, eop=0, seq_valid=1, byte_cnt=None,
                acc_sum_valid=0, acc_sum=0, skip_checksum_check=0):
        """Stage a valid beat for the coming cycle.

        byte_cnt defaults to a full beat. acc_sum_valid, acc_sum and
        skip_checksum_check belong on the last beat of a packet.
        """
        self.in_valid = 1
        self.beat = {
            "data": data & DATA_MASK,
            "seq": seq & SEQ_MASK,
            "seq_valid": seq_valid,
            "sop": sop,
            "eop": eop,
            "byte_cnt": BYTE_CNT_MAX if byte_cnt is None else byte_cnt,
            "skip_checksum_check": skip_checksum_check,
            "acc_sum_valid": acc_sum_valid,
            "acc_sum": acc_sum & ACC_SUM_MASK,
        }

    def _apply(self):
        d = self.dut
        b = self.beat
        d.in_valid.value = self.in_valid
        d.in_data.value = b["data"]
        d.in_seq.value = b["seq"]
        d.in_seq_valid.value = b["seq_valid"]
        d.in_sop.value = b["sop"]
        d.in_eop.value = b["eop"]
        d.in_byte_cnt.value = b["byte_cnt"]
        d.skip_checksum_check.value = b["skip_checksum_check"]
        d.acc_sum_valid.value = b["acc_sum_valid"]
        d.acc_sum.value = b["acc_sum"]
        d.out_ready.value = self.out_ready

    def _sample_before(self):
        d = self.dut
        return {
            "out_valid": int(d.out_valid.value),
            "out_data": int(d.out_data.value),
            "out_seq": int(d.out_seq.value),
            "out_seq_valid": int(d.out_seq_valid.value),
            "out_sop": int(d.out_sop.value),
            "out_eop": int(d.out_eop.value),
            "out_byte_cnt": int(d.out_byte_cnt.value),
            "cmpl_valid": int(d.cmpl_valid.value),
            "cmpl_seq": int(d.cmpl_seq.value),
            "fail_valid": int(d.fail_valid.value),
            "fail_seq": int(d.fail_seq.value),
        }

    def _sample_after(self):
        d = self.dut
        return {
            "in_ready": int(d.in_ready.value),
            "out_valid": int(d.out_valid.value),
            "out_data": int(d.out_data.value),
            "out_seq": int(d.out_seq.value),
            "out_seq_valid": int(d.out_seq_valid.value),
            "out_sop": int(d.out_sop.value),
            "out_eop": int(d.out_eop.value),
            "out_byte_cnt": int(d.out_byte_cnt.value),
        }

    async def start(self):
        """Start the clock and hold reset for a few cycles."""
        cocotb.start_soon(Clock(self.dut.clk, CLK_PERIOD_NS, "ns").start())

        self.clear()
        self.dut.rst_n.value = 0
        self._apply()

        for _ in range(5):
            await RisingEdge(self.dut.clk)

        self.dut.rst_n.value = 1
        await RisingEdge(self.dut.clk)
        self.golden.reset()

    def _check(self, got, expected, names):
        for name in names:
            assert got[name] == expected[name], (
                f"{name} mismatch: got {got[name]:#x} "
                f"expected {expected[name]:#x}"
            )

    async def step(self):
        """Run one cycle and return the DUT outputs read after the edge."""
        self._apply()
        self.golden.drive(self.in_valid, self.beat, self.out_ready)
        before = self.golden.before_edge()

        # during the cycle: what downstream takes at the coming edge
        await ReadOnly()
        got_before = self._sample_before()

        self._check(got_before, before, ["out_valid", "cmpl_valid", "fail_valid"])
        if before["cmpl_valid"]:
            self._check(got_before, before, ["cmpl_seq"])
            self.cmpl_events.append(got_before["cmpl_seq"])
        if before["fail_valid"]:
            self._check(got_before, before, ["fail_seq"])
            self.fail_events.append(got_before["fail_seq"])

        if got_before["out_valid"] and self.out_ready:
            self.delivered.append({
                "seq": got_before["out_seq"],
                "data": got_before["out_data"],
                "seq_valid": got_before["out_seq_valid"],
                "sop": got_before["out_sop"],
                "eop": got_before["out_eop"],
                "byte_cnt": got_before["out_byte_cnt"],
            })

        expected = self.golden.evaluate()

        # after the edge: the registered outputs and the next cycle's in_ready
        await RisingEdge(self.dut.clk)
        await ReadOnly()
        got = self._sample_after()

        self._check(got, expected, ["out_valid", "in_ready"])
        if expected["out_valid"]:
            self._check(got, expected, [
                "out_data", "out_seq", "out_seq_valid",
                "out_sop", "out_eop", "out_byte_cnt",
            ])

        self.clear()

        # leave the read only region, otherwise the next call cannot drive
        await NextTimeStep()

        return got


async def send_packet(tb, seq, beats, data_base=0xA0, verdict=None,
                      seq_valid_from=0, stale_seq=0, last_byte_cnt=None,
                      rnd=None):
    """Stream a whole packet, honouring in_ready.

    The beats before seq_valid_from carry stale_seq with in_seq_valid low, the
    way DEDUP_INGRESS_SUM sends them before the sequence number has arrived.

    verdict sets what the last beat carries from CHECKSUM:
      None    no acc_sum_valid
      "pass"  a total that passes
      "fail"  a total that fails
      "skip"  skip_checksum_check with a total that would fail

    in_ready is read after the edge, so it is the value for the coming cycle.
    A beat that was not taken is presented again.
    """
    if rnd is None:
        rnd = random.Random(seq)

    in_ready = int(tb.dut.in_ready.value)
    i = 0

    while i < beats:
        last = i == beats - 1

        if i < seq_valid_from:
            beat_seq = stale_seq
            beat_seq_valid = 0
        else:
            beat_seq = seq
            beat_seq_valid = 1

        acc_sum_valid = 0
        acc_sum = 0
        skip = 0
        if last and verdict == "pass":
            acc_sum_valid = 1
            acc_sum = passing_sum(rnd)
        elif last and verdict == "fail":
            acc_sum_valid = 1
            acc_sum = failing_sum(rnd)
        elif last and verdict == "skip":
            acc_sum_valid = 1
            acc_sum = failing_sum(rnd)
            skip = 1

        tb.present(
            seq=beat_seq,
            data=data_base + i,
            sop=1 if i == 0 else 0,
            eop=1 if last else 0,
            seq_valid=beat_seq_valid,
            byte_cnt=last_byte_cnt if last else None,
            acc_sum_valid=acc_sum_valid,
            acc_sum=acc_sum,
            skip_checksum_check=skip,
        )
        got = await tb.step()

        if in_ready:
            i += 1

        in_ready = got["in_ready"]


async def empty_cycles(tb, cycles=4):
    """Run cycles with no beat, so everything in flight reaches the output."""
    for _ in range(cycles):
        await tb.step()


async def complete(tb, seq):
    """Put seq in the table: a one beat packet that passes the check."""
    await send_packet(tb, seq=seq, beats=1, verdict="pass")
    await empty_cycles(tb)


async def probe(tb, seq):
    """Send a one beat packet carrying seq. True if it was delivered."""
    before = len(tb.delivered)
    await send_packet(tb, seq=seq, beats=1)
    await empty_cycles(tb)
    return len(tb.delivered) > before
