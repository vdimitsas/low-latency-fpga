"""The slice: the words the UDP checksum covers, per beat.

Random IPv4 UDP packets with a correct checksum go through the lane, with idle
cycles and stalls on both sides. On idle cycles the inputs carry noise, so a
slice that ignored in_valid would show up.

For every beat that leaves the lane, the four words of out_partial_16bit plus
out_udp_len_word must equal what a reference slice of the same beat gives:

    SOP beat     nothing
    beat 1       protocol with the TTL zeroed, and the source IP
    beat 2 on    every valid byte, up to in_byte_cnt on the last beat
    beat 3       also the UDP length a second time, for the pseudo header

Summed over a whole packet, those words must fold to 0xFFFF, which is what
CHECKSUM will check.
"""

import random
import struct

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

N_PACKETS = 500
WORD_MASK = 0xFFFF


def fold(total):
    while total >> 16:
        total = (total & WORD_MASK) + (total >> 16)
    return total


def udp_packet(rng, payload_len):
    """An IPv4 header, a UDP header and a payload, with a correct checksum."""
    payload = bytes(rng.randrange(256) for _ in range(payload_len))
    src = bytes(rng.randrange(256) for _ in range(4))
    dst = bytes(rng.randrange(256) for _ in range(4))
    sport = rng.randrange(1 << 16)
    dport = rng.randrange(1 << 16)
    udp_len = 8 + payload_len

    def sum16(data):
        if len(data) % 2:
            data += b"\0"
        return fold(sum(struct.unpack(f"!{len(data) // 2}H", data)))

    pseudo = src + dst + bytes([0, 17]) + struct.pack("!H", udp_len)
    udp = struct.pack("!HHHH", sport, dport, udp_len, 0) + payload
    checksum = ~sum16(pseudo + udp) & WORD_MASK
    if checksum == 0:
        checksum = WORD_MASK
    udp = struct.pack("!HHHH", sport, dport, udp_len, checksum) + payload

    ttl = rng.randrange(1, 256)
    ip = (bytes([0x45, 0]) + struct.pack("!H", 20 + udp_len) + bytes(4) +
          bytes([ttl, 17, 0, 0]) + src + dst)
    return ip + udp


def beats(packet):
    """(data, sop, eop, byte_cnt, bytes) per 8 byte beat, byte i in data[8i+7:8i]."""
    out = []
    for i in range(0, len(packet), 8):
        chunk = packet[i:i + 8]
        data = int.from_bytes(chunk.ljust(8, b"\xa5"), "little")
        out.append((data, i == 0, i + 8 >= len(packet), len(chunk) - 1, chunk))
    return out


def reference_beat_sums(packet):
    sums = []
    for n, (_, _, _, _, chunk) in enumerate(beats(packet)):
        total = 0
        if n == 1:
            total += chunk[1] << 8
            total += chunk[4] | (chunk[5] << 8)
            total += chunk[6] | (chunk[7] << 8)
        elif n >= 2:
            padded = chunk + b"\0" * (len(chunk) % 2)
            for k in range(0, len(padded), 2):
                total += padded[k] | (padded[k + 1] << 8)
            if n == 3:
                total += chunk[0] | (chunk[1] << 8)
        sums.append(total)
    return sums


@cocotb.test()
async def test_slice_random_packets(dut):
    """Every beat's words match the reference, and every packet folds to 0xFFFF."""
    rng = random.Random(7)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())

    dut.rst_n.value = 0
    dut.in_valid.value = 0
    dut.out_ready.value = 0
    dut.in_data.value = 0
    dut.in_sop.value = 0
    dut.in_eop.value = 0
    dut.in_byte_cnt.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1

    packets = [udp_packet(rng, rng.randrange(4, 300)) for _ in range(N_PACKETS)]
    stream = [b for p in packets for b in beats(p)]
    expected = [s for p in packets for s in reference_beat_sums(p)]

    got = []
    sent = 0
    while len(got) < len(expected):
        offer = sent < len(stream) and rng.random() < 0.7
        if offer:
            data, sop, eop, byte_cnt, _ = stream[sent]
            dut.in_valid.value = 1
            dut.in_data.value = data
            dut.in_sop.value = int(sop)
            dut.in_eop.value = int(eop)
            dut.in_byte_cnt.value = byte_cnt
        else:
            dut.in_valid.value = 0
            dut.in_data.value = rng.getrandbits(64)
            dut.in_sop.value = rng.randrange(2)
            dut.in_eop.value = rng.randrange(2)
            dut.in_byte_cnt.value = rng.randrange(8)
        dut.out_ready.value = int(rng.random() < 0.6)

        await ReadOnly()
        if offer and int(dut.in_ready.value):
            sent += 1
        if int(dut.out_valid.value) and int(dut.out_ready.value):
            words = int(dut.out_partial_16bit.value)
            total = sum((words >> (16 * k)) & WORD_MASK for k in range(4))
            got.append(total + int(dut.out_udp_len_word.value))
        await RisingEdge(dut.clk)

    for n, (g, e) in enumerate(zip(got, expected)):
        assert g == e, f"beat {n}: words sum to {g:#x}, expected {e:#x}"

    start = 0
    for n, packet in enumerate(packets):
        count = len(beats(packet))
        assert fold(sum(got[start:start + count])) == WORD_MASK, (
            f"packet {n} does not fold to 0xFFFF"
        )
        start += count
