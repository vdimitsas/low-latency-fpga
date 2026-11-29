# checksum

The **checksum** block adds up the UDP checksum of each packet the arbiter
serves. It sits between `market_line_arbiter` and `dedup_egress` in the
`udp_parser` pipeline.

## Context

The checksum work is split across the pipeline. `seq_extract_slice` keeps the
words the UDP checksum covers in each beat, `dedup_ingress_sum` adds them into a
19-bit beat sum, and this block adds the beat sums of a packet into a 26-bit
total. `dedup_egress` compares the total with 0xFFFF.

## Behaviour

Beats pass straight through one boundary register. The total leaves on
`acc_sum` with the EOP beat, marked by `acc_sum_valid`. A UDP checksum field of
0 means the sender did not compute one, and `skip_checksum_check` tells
`dedup_egress` to skip the check.

`in_ready` comes straight from a flop. A one beat skid buffer holds the beat
that arrives as a stall begins, so every beat is loaded once and the output has
no gap when the stall ends.

How each of those works is in
[`docs/checksum_design.md`](docs/checksum_design.md), sections 3 and 4.

## Timing

Closes at 325 MHz on a Xilinx Kintex-7 `xc7k160tffg676-3`, WNS **+0.989 ns**
post synthesis.

```bash
cd sta && vivado -mode batch -source run.tcl
```

## Verification

Block level verification is still to be done.
