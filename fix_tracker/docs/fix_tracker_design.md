# fix_tracker Microarchitecture Specification

## 1. Purpose and scope

This document describes the microarchitecture of `fix_tracker`, the block that
gives `market_line_arbiter` hints about which feeds contain a fix. A fix is a new
copy of a packet that failed its checksum.

`dedup_egress` reports each failed packet, and the block keeps its sequence ID in
a table. It compares the table with the sequence IDs leaving `dedup_ingress_sum`.
When a feed brings one of them, the block marks that feed, and the arbiter serves
it first the next time it picks a feed.

The block sits outside the datapath and adds no latency to any packet.

## 2. Interface

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `N_FEEDS` | 4 | Number of feeds. |
| `SEQ_W` | 32 | Width of the sequence ID. |
| `FIX_DEPTH` | 8 | Failed packets tracked at the same time. A power of 2, at least 4. |

### Ports

| Port | Dir | Width | Meaning |
|---|---|---|---|
| `clk` | in | 1 | Clock. |
| `rst_n` | in | 1 | Active low synchronous reset. |
| `fail_valid` | in | 1 | A packet failed its checksum. |
| `fail_seq` | in | `SEQ_W` | Sequence ID of the failed packet. |
| `in_valid` | in | `N_FEEDS` | Beat valid, per feed. |
| `in_sop` | in | `N_FEEDS` | First beat of a packet, per feed. |
| `in_eop` | in | `N_FEEDS` | Last beat of a packet, per feed. |
| `in_seq_valid` | in | `N_FEEDS` | Sequence ID valid, per feed. |
| `in_seq` | in | `SEQ_W` per feed | Sequence ID of the packet on each feed. |
| `served_valid` | in | 1 | `served_seq` is valid. |
| `served_seq` | in | `SEQ_W` | Sequence ID of the packet the arbiter serves. |
| `invalidate_feed` | in | `N_FEEDS` | The arbiter gave up on this feed. |
| `timeout_valid` | in | 1 | A packet timed out. |
| `timeout_seq` | in | `SEQ_W` | Sequence ID of the packet that timed out. |
| `fix_avail` | out | `N_FEEDS` | This feed contains a fix. |

## 3. Microarchitecture

The block has two structures. `FAULT_PKT_STATUS` is a table with one entry for
each failed packet. `PKT_IN_PROG` holds one bit per feed, which is 1 while a
packet flows normally on that feed, from its SOP until its EOP or until the
arbiter gives up on it.

![FIX_TRACKER block diagram](fix_tracker.svg)

### FAULT_PKT_STATUS

Each entry has three fields. `fault_pkt_status_valid` marks the entry as used,
`fault_pkt_status_seq` holds the sequence ID of the failed packet, and
`fault_pkt_status_feed` has one bit per feed, which is 1 when that feed contains
a copy of the packet.

### Insert

When `fail_valid` is high, the failed packet is written in the entry that
`fault_pkt_status_free_slot` points to: its sequence ID, the valid bit at 1 and
all the feed bits at 0.

When all the entries are used, the new packet overwrites one of them, and the
overwritten packet loses its hint.

### Free slot

`priority_encoder` finds the first free entry from the valid bits, and its index
is flopped in `fault_pkt_status_free_slot`. The arbiter puts all the feeds in one
stream, one packet after the other, and a packet takes several beats. So two
fails are always several cycles apart and the next free slot is ready in time.

### Delete

An entry is deleted by clearing its valid bit. All the entries are compared with
`served_seq` and `timeout_seq` in parallel, and `remove_pkt` has one bit per
entry for the matches. So a served packet and a timeout can delete two different
entries in the same cycle.

### Feed bits

`in_seq` of every feed is compared with the sequence ID of every valid entry. On
a match, the bit of that feed is set in that entry, if the beat is valid and
`PKT_IN_PROG` of the feed is 1.

When the arbiter gives up on a packet, `invalidate_feed` clears the bits of that
feed in all the entries and its `PKT_IN_PROG`. Beats of that packet that arrive
later are ignored, because `PKT_IN_PROG` is already 0.

### fix_avail

For each feed, `fix_avail` is the OR of its bits over all the valid entries, and
it is flopped. More than one feed can have its bit at 1, and the arbiter picks
one of them.

## 4. Behaviour

This section describes the behaviour of the block with a series of examples.

### From a failed packet to its fix

1. Packet 42 from feed A fails its checksum, and the block inserts 42 in the
   table.
2. Feed B brings its own copy of 42, and two cycles later `fix_avail` is 1 for
   feed B. The first cycle sets its bit in the table and the second flops
   `fix_avail`.
3. The arbiter picks feed B the next time it is free, and serves 42.
4. The block sees 42 on `served_seq` and deletes the entry, so `fix_avail` of
   feed B goes back to 0.

If this copy fails too, 42 is inserted again and the block looks for the next
one.

### A sequence ID and an invalidate in the same cycle

1. Packet 42 is in the table. The arbiter is serving the first beats of a copy of
   42 from feed B. Its sequence ID has not arrived yet, so the entry stays.
2. Feed B goes quiet, and the arbiter gives up on it. `invalidate_feed` is 1 for
   feed B.
3. In that same cycle the beat with the sequence ID 42 arrives on feed B. This
   beat would set the bit of feed B.
4. The invalidate wins, so the bit is never set. `feed_buffer` drops this packet,
   so feed B contains no fix.

The entry of 42 stays in the table. It is deleted when the arbiter serves another
copy of 42 from any feed, or when 42 times out.

### A copy that arrived before the fail

1. Feed A and feed B both bring packet 42. The arbiter serves the copy of feed A
   first, while the whole copy of feed B waits in `feed_buffer`.
2. The copy of feed A fails its checksum, and the block inserts 42 in the table.
3. The copy of feed B passed before 42 was in the table, so the bit of feed B
   stays 0 and the arbiter gets no hint.
4. The arbiter serves the copy of feed B in its normal order. The block sees 42
   on `served_seq` and deletes the entry.

`fix_tracker` does not handle this case explicitly. Even if the bit of feed B is
not set in the table, the entry is deleted when the arbiter serves the copy of
feed B, because the delete compares only the sequence ID. If no copy of 42 is
served, 42 times out and the timeout deletes the entry.

## 5. Design decisions

### One bit per feed in every entry

The first version of the design kept one sequence ID per feed, the fix that this
feed contains. A feed can have two fixes waiting, and then the block loses track
of one of them. The following two examples describe the problem.

The arbiter is busy with another feed:

1. Packets 42 and 44 from feed A have failed.
2. The arbiter is serving a long packet from feed C and stays on it until its
   EOP.
3. Feed B brings its copy of 42, and the block keeps 42 for feed B.
4. Feed B brings its copy of 44. The place of feed B is taken, so 44 is not kept.
5. The arbiter serves 42 and the place of feed B is cleared. `fix_avail` goes to
   0 for feed B, while the fix for 44 is still waiting there.

The downstream is stalled:

1. Packets 42 and 44 from feed A have failed.
2. Feed B brings its copy of 42, and the block keeps 42 for feed B. The
   downstream stalls before 42 is served.
3. `feed_buffer` still accepts beats, so the copy of 44 comes in behind 42. The
   place of feed B is taken, so 44 is not kept.
4. The stall ends and 42 is served. `fix_avail` goes to 0 for feed B, while the
   fix for 44 is still waiting there.

In both cases the fix for 44 is not lost. The arbiter still serves it later, in
its normal order. The hint is there only to make the system faster, so that the
fix is served as soon as possible.

So the block keeps one table with an entry for each failed packet, and every
entry has one bit per feed. Feed B is marked in both entries, and deleting 42
leaves 44 in place.

### The arbiter reports the sequence ID it serves

In the first version of the interface, the arbiter reported only which feed it
served. This deletes an entry too early when a feed has older packets in front of
the fix. The following example describes the problem:

1. Packet 42 has failed. Feed B has packet 41 and then its copy of 42 waiting, so
   `fix_avail` is 1 for feed B.
2. The arbiter picks feed B and serves 41 first.
3. The block knows only that feed B was served, so it takes 41 for the fix and
   deletes the entry of 42.
4. `fix_avail` goes to 0 for feed B, while the fix is still waiting there.

Here too the fix is not lost. The arbiter still serves 42 later, in its normal
order, and the hint is there only to serve it sooner.

So `served_seq` was added to the interface, and the block deletes the entry only
when 42 itself is served.

### The feed bits are a hint

`fix_avail` changes only the order in which the arbiter serves the feeds. A late
or missing hint only delays one fix, so we keep the logic simple instead of
making the hint exact.

### Flopped fix_avail

`fix_avail` is flopped for timing reasons. `fix_tracker` is off the critical
latency path, so the hint does not need to be cycle accurate. Even if the arbiter
misses the hint because of this extra cycle, the timeout interval is long enough
for the fix to be served in time.

### An entry is deleted when a copy is served

Once the arbiter serves a copy, the hint has done its job, so the entry is
deleted right away and `fix_avail` goes back to 0. The checksum of that copy
comes later. If it fails, `dedup_egress` reports the packet again and it gets a
new entry.

## 6. Timing

Synthesised for Xilinx Kintex-7 `xc7k160tffg676-3` at 325 MHz, a 3.077 ns
period.

`sta/fix_tracker_sta_harness.sv` instantiates the block and puts a flop on every
input and output, so every path starts and ends at a flop and STA measures the
logic depth of the block with no assumed budget.

WNS **+0.061 ns** post synthesis.

## 7. Verification

Block level verification is still to be done.
