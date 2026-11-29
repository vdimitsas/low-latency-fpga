# dedup_egress

The **dedup_egress** block finishes the checksum check on the last beat of each
packet, and drops any beat whose packet has already passed it. It is the last
stage of the `udp_parser` pipeline, sitting between `checksum` and the output.

## Context

The pipeline removes duplicates twice. `dedup_ingress_sum` stops most of them at
the head. What reaches this block is traffic that got past that point because
the completion arrived too late to stop it.

A copy of a packet is streaming through the pipeline, and the completion for an
identical packet, same sequence number on another feed, lands afterwards. If it
lands while the copy is still crossing `dedup_ingress_sum`, a fragment carries on
down the pipeline. If it lands after the copy has fully passed, the whole copy
carries on. Both end up here.

## Behaviour

One stream. `market_line_arbiter` has already serialised the feeds, so this
block holds one set of comparisons.

`checksum` hands over the 26-bit total with the last beat of each packet, and
this block compares it with 0xFFFF. A pass goes into the table and back to
`dedup_ingress_sum` on `cmpl_valid`. A fail goes to `fix_tracker` and `timer` on
`fail_valid`.

Every beat arrives with its sequence number on `in_seq`, and `in_seq_valid`
marks the beats where it holds this packet's number. Nothing is parsed out of
the payload and nothing is held across a packet. Each beat is judged on its
own.

A skid buffer sits in front of one register stage, so `in_ready` comes from a
flop. A beat that goes straight into the register appears on `out_data` one
cycle later. The only thing the block does to the stream is withhold
`out_valid` on a beat whose packet has already passed.

Completions are kept in a circular table with FIFO eviction. A beat is compared
against every occupied entry.

How each of those works is in
[`docs/dedup_egress_design.md`](docs/dedup_egress_design.md), sections 3 and 4.

## Timing

Closes at 325 MHz on a Xilinx Kintex-7 `xc7k160tffg676-3`, WNS **+0.050 ns**
post synthesis. Why this block needs a synthesis harness to be measured is in
[`docs/dedup_egress_design.md`](docs/dedup_egress_design.md), section 6.

```bash
cd sta && vivado -mode batch -source run.tcl
```

## Verification

```bash
cd verification && make   # 23 tests
```

Directed tests cover passthrough, the checksum verdict, the drop, the completed
packets table, a copy cut once its sequence number arrives and flow control
through the skid buffer. Constrained random then drives three regimes against a
cycle accurate golden model that checks the outputs before and after every
clock edge. What each test establishes is in
[`docs/dedup_egress_design.md`](docs/dedup_egress_design.md), section 7.

Waveforms are off by default because tracing the long random tests segfaults
Verilator 5.036. Enable them on a short run with
`make TRACE=1 MODULE=test_midpacket`.
