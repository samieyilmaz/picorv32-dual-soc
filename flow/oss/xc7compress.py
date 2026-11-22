#!/usr/bin/env python3
"""Compress an xc7frames2bit bitstream with multi-frame writes (MFWR).

xc7frames2bit (prjxray) writes every configuration frame in one long FDRI
transfer, so a xc7a35t image is a fixed ~2.19 MB however empty the design is.
Vivado's COMPRESS TRUE avoids that by writing each distinct frame once and
then telling the device to copy the frame register to further addresses:

    CMD=WCFG, FAR=a, FDRI <one frame>      load the frame register
    CMD=MFW                                switch to multi-frame write
    MFWR (4 zero words), FAR=a1, MFWR ...  copy it to a, a1, a2, ...

This tool reuses everything xc7frames2bit wrote (header, start-up prologue,
finalisation) and only replaces the frame-data transfer: all-zero frames --
nearly all of them in a design this size -- become FAR/MFWR pairs, the rest
are written with explicit addresses. The packet shapes were taken from a
Vivado-built compressed image of this same device (see the comments below),
not from documentation; the stream has no CRC check word either way.

    xc7compress.py --part-json prjxray-db/artix7/<part>/part.json \
        --frames top.frames --in top.bit --out top_c.bit

Frame model used (the device's, as seen in Vivado's own streams):
  * FDRI data enters a frame pipeline: frame j is committed to FAR when frame
    j+1 arrives, and FAR then steps to the next address in the same bus. The
    LAST frame of a transfer is therefore never committed -- it only stays in
    the frame register. Every transfer here ends with one extra all-zero
    "pad" frame for that reason (Vivado's 202-word FDRI = 1 frame + pad).
  * CMD=WCFG followed by FAR restarts the pipeline.
  * MFWR commits the frame register to the current FAR (no auto-increment: the
    streams always rewrite FAR before each one).
"""

import argparse
import json
import struct
import sys

WORDS = 101                      # words per frame
BLOCK = {"CLB_IO_CLK": 0, "BLOCK_RAM": 1, "CFG_CLB": 2}
REG_FAR, REG_FDRI, REG_CMD, REG_MFWR = 1, 2, 4, 10
CMD_WCFG, CMD_MFW = 1, 2
NOP = 0x20000000


def t1(op, reg, n):
    return (1 << 29) | (op << 27) | (reg << 13) | n


def write_reg(reg, *vals):
    return [t1(2, reg, len(vals)), *vals]


# --- device frame addressing (from the part database) ---------------------

def load_part(path):
    """-> {(block, top, row): [(column, frame_count), ...]} sorted by column."""
    part = json.load(open(path))
    buses = {}
    for half, hv in part["global_clock_regions"].items():
        top = 0 if half == "top" else 1
        for row, rv in hv["rows"].items():
            for bus, bv in rv["configuration_buses"].items():
                cols = sorted((int(c), cv["frame_count"])
                              for c, cv in bv["configuration_columns"].items())
                buses[(BLOCK[bus], top, int(row))] = cols
    return buses


def far(block, top, row, col, minor):
    return (block << 23) | (top << 22) | (row << 17) | (col << 7) | minor


def fields(a):
    return (a >> 23) & 7, (a >> 22) & 1, (a >> 17) & 31, (a >> 7) & 1023, a & 127


def all_frames(buses):
    out = []
    for (block, top, row), cols in buses.items():
        for col, n in cols:
            out += [far(block, top, row, col, m) for m in range(n)]
    return sorted(out)


def successor(buses, a):
    """The address the device steps FAR to after a, or None at the bus end."""
    block, top, row, col, minor = fields(a)
    cols = buses[(block, top, row)]
    for k, (c, n) in enumerate(cols):
        if c == col:
            if minor + 1 < n:
                return far(block, top, row, col, minor + 1)
            if k + 1 < len(cols):
                return far(block, top, row, cols[k + 1][0], 0)
            return None
    raise KeyError(hex(a))


# --- inputs ----------------------------------------------------------------

def read_frames(path, valid):
    frames = {}
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        addr, data = line.split()
        a = int(addr, 16)
        words = tuple(int(x, 16) for x in data.split(","))
        if len(words) != WORDS:
            sys.exit(f"{path}: frame {addr} has {len(words)} words, not {WORDS}")
        if a not in valid:
            sys.exit(f"{path}: frame {addr} is not an address of this part")
        frames[a] = words
    return frames


def parse_bit(data):
    """-> (header bytes up to and incl. the 'e' length, stream words)."""
    p = 2 + struct.unpack(">H", data[:2])[0] + 2
    while True:
        key = data[p:p + 1]
        p += 1
        if key == b"e":
            length = struct.unpack(">I", data[p:p + 4])[0]
            body = p + 4
            break
        p += 2 + struct.unpack(">H", data[p:p + 2])[0]
    stream = data[body:body + length]
    if len(stream) % 4:
        sys.exit("bitstream length is not a multiple of 4")
    return data[:body], list(struct.unpack(">%dI" % (len(stream) // 4), stream))


def split_stream(words):
    """Find the frame-data transfer xc7frames2bit wrote.

    Its shape is: FAR=0, CMD=WCFG, NOP, FDRI(type 1, 0 words), FDRI(type 2,
    n words), <frame data>. Returns (prologue, epilogue) = everything before
    the FAR=0 packet and everything after the data."""
    sync = words.index(0xAA995566)
    p, packets = sync + 1, []
    while p < len(words):
        x = words[p]
        kind = x >> 29
        if kind == 1:
            n = x & 0x7FF
            packets.append((p, 1, (x >> 13) & 0x3FFF, n))
            p += 1 + n
        elif kind == 2:
            n = x & 0x7FFFFFF
            packets.append((p, 2, None, n))
            p += 1 + n
        else:
            p += 1
    for k, (pos, kind, reg, n) in enumerate(packets):
        if kind == 2 and packets[k - 1][2] == REG_FDRI:
            far_pkt = packets[k - 4]
            ok = (far_pkt[2] == REG_FAR and words[far_pkt[0] + 1] == 0
                  and packets[k - 3][2] == REG_CMD and words[packets[k - 3][0] + 1] == CMD_WCFG)
            if not ok:
                sys.exit("unexpected packets before the frame data; not an xc7frames2bit image?")
            return words[:far_pkt[0]], words[pos + 1 + n:]
    sys.exit("no type-2 FDRI transfer found; not an xc7frames2bit image?")


# --- the compressed transfer ----------------------------------------------

ZERO = (0,) * WORDS


def fdri(frames_data):
    """CMD=WCFG, FAR is written by the caller. One FDRI transfer."""
    words = [w for f in frames_data for w in f]
    if len(words) <= 0x7FF:
        return [t1(2, REG_FDRI, len(words)), *words]
    return [t1(2, REG_FDRI, 0), (2 << 29) | (2 << 27) | len(words), *words]


def build(buses, frames):
    addrs = all_frames(buses)
    zero = [a for a in addrs if frames.get(a, ZERO) == ZERO]
    data = [a for a in addrs if frames.get(a, ZERO) != ZERO]

    if not zero:
        # Every frame of this design carries data (dense FASM from a future
        # tool, say). The multi-frame-write mechanism below is built around
        # copying one all-zero frame; with none to copy there is nothing to
        # compress, and saying so beats an IndexError on zero[0].
        raise SystemExit(
            "no all-zero frames: nothing for the MFWR path to copy, "
            "write the frames uncompressed (xc7frames2bit output) instead")

    out = []
    # 1. every all-zero frame: load a zero frame into the frame register once,
    #    then copy it to each address. The first MFWR commits to the FAR that is
    #    already set, with 8 padding words as Vivado emits; the rest are
    #    FAR + a 4-word MFWR.
    out += write_reg(REG_FAR, zero[0])
    out += write_reg(REG_CMD, CMD_WCFG) + [NOP]
    out += fdri([ZERO])
    out += write_reg(REG_CMD, CMD_MFW) + [NOP] * 12
    out += [t1(2, REG_MFWR, 8)] + [0] * 8
    for a in zero[1:]:
        out += write_reg(REG_FAR, a)
        out += [t1(2, REG_MFWR, 4)] + [0] * 4

    # 2. the rest, in runs of consecutive addresses, each ending in a pad.
    groups, cur = [], []
    for a in data:
        if cur and successor(buses, cur[-1]) == a:
            cur.append(a)
        else:
            if cur:
                groups.append(cur)
            cur = [a]
    if cur:
        groups.append(cur)
    for g in groups:
        out += write_reg(REG_CMD, CMD_WCFG) + [NOP]
        out += write_reg(REG_FAR, g[0]) + [NOP]
        out += fdri([frames[a] for a in g] + [ZERO])
    return out, len(zero), len(data), len(groups)


# --- model of the device, to check the stream we emit ------------------------

def simulate(buses, words):
    """Apply a configuration stream to the frame model; -> {address: frame}."""
    mem, cur_far, buf, pending = {}, None, ZERO, None
    p = words.index(0xAA995566) + 1
    last_reg = None
    while p < len(words):
        x = words[p]
        kind = x >> 29
        if kind == 1:
            op, reg, n = (x >> 27) & 3, (x >> 13) & 0x3FFF, x & 0x7FF
            last_reg = reg
            body = words[p + 1:p + 1 + n]
            p += 1 + n
            if op != 2:
                continue
            if reg == REG_FAR:
                cur_far, pending = body[0], None
            elif reg == REG_CMD and body[0] == CMD_WCFG:
                pending = None
            elif reg == REG_MFWR:
                mem[cur_far] = buf
            elif reg == REG_FDRI and n:
                cur_far, pending, buf = feed(buses, mem, cur_far, pending, body)
        elif kind == 2:
            n = x & 0x7FFFFFF
            body = words[p + 1:p + 1 + n]
            p += 1 + n
            if last_reg == REG_FDRI:
                cur_far, pending, buf = feed(buses, mem, cur_far, pending, body)
        else:
            p += 1
    return mem


def feed(buses, mem, cur_far, pending, body):
    for i in range(0, len(body), WORDS):
        frame = tuple(body[i:i + WORDS])
        if pending is not None:
            mem[cur_far] = pending
            cur_far = successor(buses, cur_far)
        pending = frame
    return cur_far, pending, pending


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--part-json", required=True)
    ap.add_argument("--frames", required=True)
    ap.add_argument("--in", dest="inp", required=True, help="xc7frames2bit output")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    buses = load_part(args.part_json)
    valid = set(all_frames(buses))
    frames = read_frames(args.frames, valid)

    header, words = parse_bit(open(args.inp, "rb").read())
    prologue, epilogue = split_stream(words)
    body, nzero, ndata, ngroups = build(buses, frames)

    # Check the stream against the model before writing it: every frame of the
    # part must end up exactly as the frames file says (missing = zero).
    mem = simulate(buses, prologue + body + epilogue)
    bad = [a for a in valid if mem.get(a, None) != frames.get(a, ZERO)]
    if bad:
        sys.exit(f"model check failed for {len(bad)} frame(s), e.g. {hex(bad[0])}")

    new = prologue + body + epilogue
    stream = struct.pack(">%dI" % len(new), *new)
    # The 'e' length field is the last 4 bytes of the header.
    hdr = header[:-4] + struct.pack(">I", len(stream))
    open(args.out, "wb").write(hdr + stream)
    print(f"{len(valid)} frames: {nzero} zero (MFWR), {ndata} data in {ngroups} runs;"
          f" {len(words) * 4} -> {len(new) * 4} stream bytes"
          f" ({100 * len(new) / len(words):.0f}%)")


if __name__ == "__main__":
    main()
