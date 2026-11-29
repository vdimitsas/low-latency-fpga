# dedup_egress Microarchitecture Specification

## 1. Purpose and scope

`dedup_egress` is the last stage of the parser before the output. It finishes
the checksum check on the last beat of each packet, and drops any beat whose
sequence number has already passed it.

The pipeline removes duplicates twice. `DEDUP_INGRESS_SUM` sits at the head and
stops most of them. `dedup_egress` sits at the tail and stops what got through.

What gets through is traffic that passed `DEDUP_INGRESS_SUM` before the completion
arrived. A copy of a packet is streaming through the pipeline. The completion
for an identical packet, same sequence number on a different feed, lands
afterwards. Two shapes come out of that:

- The completion lands while the copy is still crossing `DEDUP_INGRESS_SUM`. The
  rest of that copy is cut and a fragment carries on down the pipeline. The
  fragment has a SOP and no EOP.
- The completion lands after the copy has fully passed `DEDUP_INGRESS_SUM`. The
  whole copy carries on.

Neither can be stopped where it happened, because the completion is always
later than the decision to forward. `FEED_BUFFER` holds no table and takes no
completion, for the same reason. So both shapes arrive here, and both carry a
sequence number that is now in the table.

`CHECKSUM` adds up the words the UDP checksum covers and hands the 26-bit total
to this block with the last beat of the packet. This block compares it with
0xFFFF. A pass writes the sequence number into the table and reports a
completion to `DEDUP_INGRESS_SUM` on `cmpl_valid` and `cmpl_seq`. A fail raises
`fail_valid` and `fail_seq` to `FIX_TRACKER` and `TIMER`.

`dedup_egress` handles one stream. `MARKET_LINE_ARBITER` has already
serialised the feeds by the time the data reaches this block. That makes it a
much smaller block than `DEDUP_INGRESS_SUM`: one set of comparisons instead of
`N_FEEDS` sets.

This block does not extract the sequence number. It arrives on `in_seq` with
`in_seq_valid`, put there by `DEDUP_INGRESS_SUM` and carried untouched through
`FEED_BUFFER`, `MARKET_LINE_ARBITER` and `CHECKSUM`.

## 2. Interface

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `DATA_W` | 64 | Payload width of one beat, in bits |
| `SEQ_W` | 32 | Width of a sequence number, in bits |
| `CPT_DEPTH` | 8 | Number of entries in the completed packets table |

`CPT_DEPTH` must be at least 1. This is checked at elaboration.

### Ports

| Port | Direction | Width | Meaning |
|---|---|---|---|
| `clk` | in | 1 | Clock |
| `rst_n` | in | 1 | Active low synchronous reset. |
| `in_valid` | in | 1 | A beat is being offered |
| `in_ready` | out | 1 | The block accepts a beat this cycle |
| `in_data` | in | `DATA_W` | Beat payload |
| `in_seq` | in | `SEQ_W` | Sequence number of the packet this beat belongs to |
| `in_seq_valid` | in | 1 | `in_seq` holds this packet's sequence number on this beat |
| `in_sop` | in | 1 | First beat of a packet |
| `in_eop` | in | 1 | Last beat of a packet |
| `in_byte_cnt` | in | `$clog2(DATA_W/8)` | Index of the last valid byte in the beat |
| `out_valid` | out | 1 | A beat is being presented downstream |
| `out_ready` | in | 1 | Downstream accepts a beat this cycle |
| `out_data` | out | `DATA_W` | Beat payload |
| `out_seq` | out | `SEQ_W` | Sequence number, passed through |
| `out_seq_valid` | out | 1 | Passed through |
| `out_sop` | out | 1 | First beat of a packet |
| `out_eop` | out | 1 | Last beat of a packet |
| `out_byte_cnt` | out | `$clog2(DATA_W/8)` | Passed through |
| `skip_checksum_check` | in | 1 | The packet's UDP checksum field is zero, so the checksum check is skipped |
| `acc_sum_valid` | in | 1 | `acc_sum` holds the packet's total on this beat |
| `acc_sum` | in | 26 | Sum of the 16-bit words the UDP checksum covers |
| `cmpl_valid` | out | 1 | A packet passed the checksum check this cycle |
| `cmpl_seq` | out | `SEQ_W` | Sequence number of the packet that passed |
| `fail_valid` | out | 1 | A packet failed the checksum check this cycle |
| `fail_seq` | out | `SEQ_W` | Sequence number of the packet that failed |

### Environment assumption

Upstream holds `in_valid`, `in_data`, `in_seq`, `in_seq_valid`, `in_sop`,
`in_eop`, `in_byte_cnt`, `skip_checksum_check`, `acc_sum_valid` and `acc_sum`
stable while `in_ready` is low.

`in_seq_valid` is low on the beats before the packet's sequence number has
arrived, and high from that beat to the last beat. On the low beats, `in_seq`
still holds the previous packet's number. Every packet carries a sequence
number, so `in_seq_valid` is high on its last beat.

`acc_sum_valid` is high on the last beat of a packet only. `acc_sum` and
`skip_checksum_check` are read only on that beat.

## 3. Microarchitecture

The block has four parts: the skid buffer with its input mux, the checksum
check, the completed packets table with its comparison logic, and the boundary
register. The checksum check and the table comparison work on the beat that
loads into the boundary register. The table comparison result, `cpt_match`,
registers with the beat as `cpt_match_q`. The checksum check result writes the
table in the same cycle, and the boundary register loads `cmpl_valid_q` and
`fail_valid_q` from it.

![DEDUP_EGRESS block diagram](dedup_egress.svg)

### Skid buffer and input mux

`in_ready` comes straight from a flop:

```
in_ready = ~skid_valid;
```

The skid buffer holds one beat in `skid_data`, `skid_seq`, `skid_seq_valid`,
`skid_sop`, `skid_eop`, `skid_byte_cnt`, `skid_skip_checksum_check`,
`skid_acc_sum_valid` and `skid_acc_sum`, with `skid_valid` marking it full.

```
skid_valid_set   = in_valid & in_ready & valid_q & ~(out_ready ^ skid_valid);
skid_valid_clear = skid_valid & out_ready;
```

With the skid buffer empty, the set is a beat arriving while the boundary
register is full and `out_ready` is low. It clears when downstream takes the
beat in the boundary register, which is the cycle its own beat moves in.

The mux puts the skid buffer's beat in front of everything while it is full,
and the upstream beat otherwise:

```
sel_input_valid = (in_valid & in_ready) | skid_valid;
sel_input_data  = skid_valid ? skid_data : in_data;   // the same for every field
```

Everything after the mux works on `sel_input_*`.

### Checksum check

The packet passes when the ones' complement fold of `acc_sum` is 0xFFFF. The
fold adds the low 16 bits and the high 10 bits, then adds the carry back in.

The low 16 bits are at most 0xFFFF and the high 10 bits at most 0x3FF, so
their sum is at most 0xFFFF + 0x3FF = 0x103FE. When that sum carries, its low
16 bits are at most 0x03FE, and adding the carry back gives at most 0x03FF,
well below 0xFFFF.

A smaller carry ends lower still. With low 16 bits of 0xFFFF and high 10 bits
of 0x003, the sum is 0x10002. It carries, and the result is 0x0002 + 1 =
0x0003. Every sum that carries ends somewhere from 0x0001 to 0x03FF, so it
fails.

So the packet passes only when the low 16 bits plus the high 10 bits are
exactly 0xFFFF, with no carry. Two numbers add to exactly 0xFFFF only when one
is the bitwise inverse of the other, so the checksum check is an equality compare:

```
allFs = (sel_input_acc_sum[15:0] == ~{6'b0, sel_input_acc_sum[25:16]});

checksum_passed = sel_input_acc_sum_valid &&  (sel_input_skip_checksum_check || allFs);
checksum_failed = sel_input_acc_sum_valid && !(sel_input_skip_checksum_check || allFs);
```

### Completed packets table

The table is `cpt_seq`, `cpt_occupied` and `cpt_wr_ptr`. It holds up to
`CPT_DEPTH` sequence numbers that passed the checksum check.

It is written on

```
sel_input_valid && boundary_ready && checksum_passed
```

which is true once per passing packet, on the cycle its last beat loads into
the boundary register. The entry goes in at `cpt_wr_ptr`, which then advances
and wraps. Once the table has wrapped, each new entry overwrites the oldest.

There is no full condition. The table is a bounded window of recent
completions.

### Comparison logic

```
cpt_match[e] = sel_input_seq_valid && cpt_occupied[e] && (cpt_seq[e] == sel_input_seq);
```

`cpt_match` compares the selected beat's sequence number against every
occupied entry. That is `CPT_DEPTH` equality comparisons of `SEQ_W` bits. One
stream, so this is `N_FEEDS` times narrower than the same logic in
`DEDUP_INGRESS_SUM`.

`sel_input_seq_valid` qualifies the table comparison. On the beats before the sequence
number has arrived, `in_seq` still holds the previous packet's number, which
has usually just passed and is in the table.

Vivado maps wide equality comparisons onto CARRY4 carry chains, which is
visible in the timing report for this block.

### The pipeline cut

`cpt_match` is registered with the beat into `cpt_match_q`. The drop is decided
on the far side of that register, from the registered result.

```
boundary_ready = ~valid_q | out_ready;
```

On `boundary_ready` the boundary register loads `valid_q`, `data_q`, `sop_q`,
`eop_q`, `seq_q`, `seq_valid_q`, `byte_cnt_q` and `cpt_match_q` from the
selected beat, `cmpl_valid_q` and `fail_valid_q` from the result, and
`cmpl_seq_q` and `fail_seq_q` from `sel_input_seq`.

`cmpl_valid` and `fail_valid` are not part of the valid/ready flow.
`cmpl_valid` writes straight into the completed packets table in
`DEDUP_INGRESS_SUM`, and `fail_valid` goes to `FIX_TRACKER` and `TIMER`, so each
must be high for one cycle only. Gating them with `out_ready` makes them high
on the cycle the last beat leaves the boundary register:

```
cmpl_valid = cmpl_valid_q & out_ready;
fail_valid = fail_valid_q & out_ready;
```

## 4. Behaviour

### One cycle datapath

A beat that goes straight into the boundary register appears on the outputs
one cycle after it is accepted.

### The drop decision

```
drop = valid_q && (|cpt_match_q);
```

An OR reduction over `CPT_DEPTH` registered bits. One level of logic. All the
comparison work happened in the previous cycle.

`out_valid` is `valid_q && !drop`. A dropped beat is not presented downstream.
`out_data`, `out_seq`, `out_seq_valid`, `out_sop`, `out_eop` and
`out_byte_cnt` are the registered values passed straight through.

### The next beat sees the new entry

The table is written as a passing last beat loads into the boundary register.
The next beat loads at least one cycle later and compares against the table
then, so the entry is already there.

### No decision is remembered from one beat to the next

There is no per packet flag. Each beat is judged on its own `in_seq`, from the
beat the sequence number arrives on. The beats before it are not compared, and
pass.

So a copy whose twin has passed goes out up to the beat before its sequence
number, and from that beat on every beat matches the table and is dropped. A
fragment with a SOP and no EOP reaches the output. The next packet's beats
carry a different sequence number, or `in_seq_valid` low, and pass.

### Ordering

In the assembled pipeline a copy and its twin cannot overlap in this block.
`MARKET_LINE_ARBITER` serves one packet at a time, so the twin's last beat has
passed the checksum check before the copy starts. The entry is
therefore in the table before the copy's sequence number arrives.

### Flow control

```
in_ready = ~skid_valid;
```

`in_ready` drops only while the skid buffer holds a beat. A dropped beat in the
boundary register waits for `out_ready` like any other beat.

### A stall

With A in the boundary register and downstream stalled:

1. Beat B arrives while `in_ready` is still 1. The boundary register is full,
   so B goes into the skid buffer, and `in_ready` is 0 from the next cycle.
   Upstream holds its next beat, C.
2. The stall continues. Nothing moves.
3. `out_ready` returns. A leaves, B moves from the skid buffer into the
   boundary register, and the skid buffer clears. `in_ready` is still 0 on this
   cycle.
4. `in_ready` is 1 again. C arrives and goes straight into the boundary
   register as B leaves.

Once the stall ends, downstream sees A, B and C on consecutive cycles. Every
beat is loaded once, so a passing last beat writes the table once, and
`cmpl_valid` is high once, when it leaves.

## 5. Design decisions

### The checksum check finishes here

The checksum check needs the whole packet, so it can only finish on the last beat.
`CHECKSUM` hands over the total, and this block compares it. That keeps
`CHECKSUM`'s cycle to a single add, and costs no extra cycle, because
every beat passes through this block's boundary register anyway.

### An equality compare for the checksum check

The fold is two adds in series. The equality compare gives the same result with no
adder, and it sits on the longest path in the block, from the input mux to
the table write enable.

### No sequence extraction

The sequence number arrives on `in_seq`. This block does not slice it out of
the payload and does not hold it across a packet.

Compared to `DEDUP_INGRESS_SUM` there is no `SEQ_OFFSET`, no slicing logic, no
`seq_regs`, and no multiplexer choosing between a freshly sliced value and a
held one.

### The register cut stays

An obvious question: the front end here is simpler than in `DEDUP_INGRESS_SUM`, so
why keep the register between the table comparisons and the drop?

Because that is not what the cut was for. In `DEDUP_INGRESS_SUM` the failing path
was the table comparison logic feeding the OR reduction. The sequence extraction was
not the problem. That structure is unchanged here, so the cut stays.

### FIFO eviction, no full condition

The write pointer overwrites the oldest entry on wrap. Entries carry no
timestamp and are never aged out.

The table has no full condition and this block never applies backpressure
because of it. A completion arriving when the table is full overwrites the
oldest entry and the pipeline keeps moving. The alternative, stalling until an
entry frees, would put the completion path in control of the datapath. Nothing
frees an entry on its own, so the stall would never end.

The consequence is a bounded window. A copy arriving after its completion has
been evicted passes through. That is a known limitation, and it is tested as
intended behaviour.

### A repeated completion is not suppressed

A copy that reaches this block with its last beat also passes the checksum check. Its
sequence number is written again and takes a second slot, and `cmpl_valid`
reports it to `DEDUP_INGRESS_SUM` again. Suppressing the write would put
`cpt_match` on the table write enable, which is already the longest path in the
block.

### Flopped in_ready

`in_ready` comes straight from `skid_valid`, so the ready path does not pass
through the block combinationally. The cost is one beat of storage and the mux
in front of the checksum check and the table comparison, which sits on the
longest path.

`drop` stays out of `boundary_ready`, so the skid buffer control is the same as
in `CHECKSUM`.

### CPT_DEPTH of 8

Eight entries is the default. It is deep enough to cover
the gap between a completion and a late copy under normal traffic, and small
enough that the table comparison logic stays cheap.

The parameter is there so the depth can be raised if the assembled pipeline
shows copies arriving later than eight completions apart.

## 6. Timing

### Method

Synthesis and static timing analysis run from `sta/` with
`vivado -mode batch -source run.tcl`. Target part is a Xilinx Kintex-7
`xc7k160tffg676-3` at 325 MHz, a period of 3.077 ns.

The toplevel is `dedup_egress_sta_harness`. The harness flops every input and
every output of the block.

The harness is needed even though `dedup_egress` holds registers internally.
In a standalone synthesis every port of the block sits on the I/O boundary, and
no input or output delay is declared, so any path that starts or ends at a port
is not timed. Flopping every port turns those paths into register to register
paths and brings them into the report.

The harness flops are an artefact of the measurement.

### Result

**WNS +0.050 ns** at 325 MHz, post synthesis.

## 7. Verification

The suite is cocotb driving Verilator, in `verification/`. Run it with `make`.
A single file runs with `make MODULE=<name>`. Waveforms are off by default and
enabled with `make TRACE=1 MODULE=<name>`. Verilator 5.036 segfaults when
tracing the long random runs.

There is no wrapper module. `dedup_egress` has no packed two dimensional ports,
so cocotb drives it directly and it is the toplevel.

### Golden model

`GoldenDedupEgress` in `dedup_egress_common.py` is a cycle accurate model of
the block, written in Python. It has the same state: the skid buffer, the
table, and the boundary register.

It has three methods. `drive` puts this cycle's inputs on the model, the way
wires hold them. `before_edge` reports what downstream sees during the cycle:
`out_valid`, `cmpl_valid` and `fail_valid`, with their sequence numbers.
`evaluate` decides everything from the state and the inputs before the edge,
then writes the table and loads the boundary register and the skid buffer, then
reports the outputs after the edge.

The model checks the total with the full fold, so the equality compare in the RTL is
checked against an independent reference.

`DedupEgressTB.step` runs one cycle and reads the DUT twice. Before the edge,
at `ReadOnly`, it checks `out_valid`, `cmpl_valid` and `fail_valid`, with
`cmpl_seq` and `fail_seq` when they are high. It also records what downstream
takes at that edge: the beat into `delivered` when `out_valid` and `out_ready`
are both high, and the sequence numbers into `cmpl_events` and `fail_events`.
After the edge it checks `out_valid`, `in_ready`, and the registered beat when
one is presented.

`in_ready` comes from a flop, so the value read after the edge is the one for
the coming cycle. `send_packet` holds it and presents a beat again until it is
taken.

The model check in `step` runs on every cycle of every test. The directed tests make
their own claims on `delivered`, `cmpl_events` and `fail_events`.

### Directed coverage

| File | What it covers |
|---|---|
| `test_passthrough.py` | An empty table passes everything. A populated table does not drop unrelated sequence numbers. |
| `test_dedup_egress_core.py` | A passing packet completes and a later copy is dropped. A copy right behind its twin is dropped. A failing packet is reported and stays out of the table. A skipped check passes. An unrelated beat survives. Beats before the sequence number arrives are not compared. |
| `test_cpt.py` | A completion is written. The write pointer advances. The table wraps and evicts the oldest. A straggler outside the window passes. A repeated completion takes a second slot. |
| `test_midpacket.py` | A copy goes out up to the beat before its sequence number, and the rest is dropped. The next packet is unaffected. |
| `test_backpressure.py` | An empty stage takes two beats with the consumer closed. A long stall loses and repeats nothing. A dropped beat waits for `out_ready`. A whole packet survives backpressure. A last beat held through a stall writes the table and reports once. |

### Constrained random

`test_random.py` runs three configurations against the golden model. The
traffic follows the rules of the real stream. Upstream holds a beat until
`in_ready` takes it. A packet's first beats carry the previous sequence number
with `in_seq_valid` low. The last beat carries a total that passes, fails or is
skipped. An empty cycle has random values on every input other than `in_valid`.

Sequence numbers come from a small pool so copies collide with completed
entries often. The second configuration uses a pool of six, so almost every
packet is a copy. The third holds downstream closed most of the time, so the
skid buffer works hardest there.
