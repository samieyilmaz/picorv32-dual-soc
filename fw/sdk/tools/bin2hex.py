#!/usr/bin/env python3
"""Convert a raw binary into a Verilog $readmemh hex image.

Two modes:

  byte mode (default): sim/vendor/spiflash.v's format -- an @address
    directive followed by 16 space-separated bytes per line. The payload
    needs an explicit offset because spiflash.v loads a 16 MB byte array
    and has to land the image where the SoC will read it from.

      bin2hex.py <bin> <hex> <offset>

  --words mode: one 32-bit little-endian word per line, no address
    directive, padded with zero words out to a fixed line count. This is
    the format $readmemh wants for rtl/soc/bootrom.v -- a plain reg [31:0]
    array with no offset of its own. Used only for
    fw/boot/bootloader.{elf,hex}: 2048 words is exactly the 8 KB boot ROM.

      bin2hex.py --words <bin> <hex> [pad_words]   (default 2048)
"""
import sys

WORDS_DEFAULT_PAD = 2048   # 8 KB / 4 bytes -- the boot ROM's word count


def write_bytes(src, dst, offset):
    data = open(src, "rb").read()
    with open(dst, "w") as f:
        f.write("@%08X\n" % offset)
        for i in range(0, len(data), 16):
            f.write(" ".join("%02X" % b for b in data[i:i + 16]) + "\n")
    print("%s: %d bytes at 0x%08X" % (dst, len(data), offset))


def write_words(src, dst, pad_words):
    data = open(src, "rb").read()
    if len(data) % 4:
        data += b"\x00" * (4 - len(data) % 4)   # pad a trailing partial word
    words = len(data) // 4
    if words > pad_words:
        sys.exit("%s: %d words exceeds the %d-word image" % (src, words, pad_words))
    with open(dst, "w") as f:
        for i in range(0, len(data), 4):
            f.write("%08x\n" % int.from_bytes(data[i:i + 4], "little"))
        for _ in range(pad_words - words):
            f.write("%08x\n" % 0)
    print("%s: %d words + %d padding = %d" % (dst, words, pad_words - words, pad_words))


if __name__ == "__main__":
    argv = sys.argv[1:]
    if argv and argv[0] == "--words":
        src, dst = argv[1], argv[2]
        pad_words = int(argv[3], 0) if len(argv) > 3 else WORDS_DEFAULT_PAD
        write_words(src, dst, pad_words)
    else:
        src, dst, offset = argv[0], argv[1], int(argv[2], 0)
        write_bytes(src, dst, offset)
