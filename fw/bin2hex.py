#!/usr/bin/env python3
"""Convert a raw binary into a $readmemh byte image placed at a flash offset.

sim/vendor/spiflash.v loads its 16MB byte array with $readmemh, so the payload
has to carry an explicit @address directive to land where the SoC will read it.
"""
import sys

src, dst, offset = sys.argv[1], sys.argv[2], int(sys.argv[3], 0)
data = open(src, "rb").read()

with open(dst, "w") as f:
    f.write("@%08X\n" % offset)
    for i in range(0, len(data), 16):
        f.write(" ".join("%02X" % b for b in data[i:i + 16]) + "\n")

print("%s: %d bytes at 0x%08X" % (dst, len(data), offset))
