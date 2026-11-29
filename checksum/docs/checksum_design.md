# checksum Microarchitecture Specification

## 1. Purpose and scope

This document describes the microarchitecture of `checksum`, the stage after
`market_line_arbiter` that adds up the UDP checksum of each served packet.

The UDP checksum is a ones' complement sum of 16-bit words. It covers the UDP
header, the payload, and four fields taken from the headers, called the pseudo
header: source IP, destination IP, protocol and UDP length. `seq_extract_slice`
keeps the words the checksum covers in each beat, and `dedup_ingress_sum` adds
them into a 19-bit beat sum that travels with the beat.

This block adds the beat sums of a packet into a 26-bit total and hands it to
`dedup_egress` with the EOP beat. `dedup_egress` compares the total with
0xFFFF. On beat 3 the block also checks the UDP checksum field. A field of 0
means the sender did not compute a checksum, and the block flags the packet so
that the check is skipped.

Beats pass straight through one boundary register. `checksum` never originates
a stall: every stall comes from downstream.

## 2. Interface

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `DATA_W` | 64 | Datapath width in bits. |
| `SEQ_W` | 32 | Width of the sequence ID. |

The byte count width is not a parameter. The ports declare it as
`$clog2(DATA_W/8)` directly.

### Ports

| Port | Dir | Width | Meaning |
|---|---|---|---|
| `clk` | in | 1 | Clock. |
| `rst_n` | in | 1 | Active low synchronous reset. |
| `in_valid` | in | 1 | Beat valid. |
| `in_ready` | out | 1 | The block accepts a beat this cycle. |
| `in_data` | in | `DATA_W` | Beat data. |
| `in_seq` | in | `SEQ_W` | Sequence ID of the packet. |
| `in_seq_valid` | in | 1 | Sequence ID valid. Passed through. |
| `in_sop` | in | 1 | First beat of a packet. |
| `in_eop` | in | 1 | Last beat of a packet. |
| `in_byte_cnt` | in | `$clog2(DATA_W/8)` | Index of the last valid byte in the beat. |
| `in_beat_sum` | in | 19 | Sum of the beat's words for the UDP checksum. |
| `out_valid` | out | 1 | Beat valid downstream. |
| `out_ready` | in | 1 | Downstream accepts a beat this cycle. |
| `out_data` | out | `DATA_W` | Beat data, unchanged. |
| `out_seq` | out | `SEQ_W` | Passed through. |
| `out_seq_valid` | out | 1 | Passed through. |
| `out_sop` | out | 1 | Passed through. |
| `out_eop` | out | 1 | Passed through. |
| `out_byte_cnt` | out | `$clog2(DATA_W/8)` | Passed through. |
| `skip_checksum_check` | out | 1 | The packet's UDP checksum field is 0, so the check is skipped. |
| `acc_sum_valid` | out | 1 | High on the EOP beat: `acc_sum` holds the packet's total. |
| `acc_sum` | out | 26 | Sum of the packet's beat sums. |

### Environment assumption

Upstream holds `in_valid`, `in_data`, `in_seq`, `in_seq_valid`, `in_sop`,
`in_eop`, `in_byte_cnt` and `in_beat_sum` stable while `in_ready` is low.

## 3. Microarchitecture

The block has four parts: the skid buffer with its input mux, the beat counter
with the zero checksum field flag, the accumulator, and the boundary register.

![CHECKSUM block diagram](checksum.svg)

### Skid buffer and input mux

`in_ready` comes straight from a flop:

```
in_ready = ~skid_valid;
```

The skid buffer holds one beat in `skid_data`, `skid_seq`, `skid_seq_valid`,
`skid_sop`, `skid_eop`, `skid_byte_cnt` and `skid_beat_sum`, with `skid_valid`
marking it full.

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

Everything after the mux works on `sel_input_*`. The counter, the accumulator
and `no_check` update only when a beat loads into the boundary register, on
`sel_input_valid && boundary_ready`.

### Beat counter and zero checksum field

`init_beat_ctr` is set to 1 when a SOP beat loads and counts up on every beat
after it, stopping at `INITIAL_BEATS_NUM`, which is 4. It marks beat 3, the
beat that carries the UDP checksum field in `sel_input_data[31:16]`.

`no_check` is set on beat 3 when that field is 0, and cleared on SOP.

### Accumulator

```
if (SOP loads)         checksum_acc <= 0;
else if (a beat loads) checksum_acc <= checksum_acc + sel_input_beat_sum;
```

The SOP beat holds no covered field, so its beat sum is 0 and the accumulator
starts from 0.

`checksum_acc` is 26 bits. A packet is at most 1500 bytes, so the checksum
covers at most 746 words: 740 from the UDP header and payload, and 6 from the
pseudo header. 746 × 0xFFFF is 0x2E8FD17, which fits in 26 bits.

### Boundary register

```
boundary_ready = ~valid_q | out_ready;
```

On `boundary_ready` the boundary register loads the beat. The beat outputs come
straight from it, and so do the checksum outputs:

```
acc_sum_valid       = valid_q & eop_q;
acc_sum             = checksum_acc;
skip_checksum_check = no_check;
```

`checksum_acc` updates on the same edge as the boundary register, so when the
EOP beat is in the boundary register, `checksum_acc` already includes it.

## 4. Behaviour

### One cycle datapath

A beat that goes straight into the boundary register appears on `out_data` one
cycle after it is accepted.

### The total on the EOP beat

`acc_sum_valid` is high while the EOP beat is in the boundary register, and
`acc_sum` then holds the packet's total. A stall holds the EOP beat in the
boundary register, and the accumulator and `no_check` hold with it, because
they only update when a beat loads.

### A stall

![skid buffer sequence](checksum_skid.svg)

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
beat is loaded once.

## 5. Design decisions

### Only the accumulation here

The UDP checksum needs each beat masked, its five words added, and the result
accumulated, and at 325 MHz each of those needs a cycle of its own.
`seq_extract_slice` masks, `dedup_ingress_sum` adds, and this block
accumulates, each in a register stage the pipeline already has.

### The compare happens in dedup_egress

The total is 26 bits wide and unfolded. Folding it and comparing it with 0xFFFF
on top of the add would lengthen this block's cycle. `dedup_egress` has a
boundary register of its own, so the compare runs there with no extra cycle.

### Flopped in_ready

`in_ready` comes straight from `skid_valid`, so the ready path does not pass
through the block combinationally. The cost is one beat of storage and the mux
in front of the accumulator.

## 6. Timing

Synthesised for Xilinx Kintex-7 `xc7k160tffg676-3` at 325 MHz, a 3.077 ns
period.

`sta/checksum_sta_harness.sv` instantiates the block and puts a flop on every
input and output, so every path starts and ends at a flop and STA measures the
logic depth of the block with no assumed budget.

WNS **+0.989 ns** post synthesis.

## 7. Verification

Block level verification is still to be done.
