# fix_tracker

The **fix_tracker** block gives `market_line_arbiter` hints about which feeds
contain a fix, so that it can serve them sooner. A fix is a new copy of a packet
that failed its checksum.

The block stops keeping track of a packet when a copy of it is served or when it
times out.

## Context

- `dedup_egress` reports the packets that failed their checksum.
- `dedup_ingress_sum` sends out the incoming packets of every feed, and the
  block looks there for new copies.
- `market_line_arbiter` receives the hints. It reports back which packet it
  serves and which feed it gave up on.
- `timer` reports the packets that timed out.

How the block works is in
[`docs/fix_tracker_design.md`](docs/fix_tracker_design.md).

## Timing

Closes at 325 MHz on a Xilinx Kintex-7 `xc7k160tffg676-3`, WNS **+0.061 ns**
post synthesis.

```bash
cd sta && vivado -mode batch -source run.tcl
```

## Verification

Block level verification is still to be done.
