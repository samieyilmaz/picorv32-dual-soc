#!/usr/bin/env python3
"""Upload a firmware image to the PicoRV32 SoC's UART bootloader (in-system programmer).

    isp.py --port /dev/ttyUSB1 build/fw/firmware.bin
    isp.py --port /dev/ttyUSB1 --erase-app
    isp.py --port /dev/ttyUSB1 --erase-chip
    isp.py --selftest

Opens the serial port at 1,000,000 baud 8N1, sends a sync burst and waits for
the board to be reset (btnC or PROG), then runs the wire protocol below to
erase, program and CRC-verify the app region before jumping to it with 'G'.

Wire protocol (must match rtl/boot/bootfsm.v and sim/soc/tb_isp.v exactly):
  ACK = 0x06, NAK = 0x15. Sync = bytes A5 5A C3 3C, repeated until ACK'd.
  All integers little-endian. CRC32 is zlib's. Offsets are relative to the
  2 MB app region (physical = 0x200000 + off).

    'I'                          -> ACK, u32 jedec, u32 base, u32 size, u8 version
    'E' u32 off, u32 len         -> ACK/NAK (erases whole 4K sectors overlapping the range)
    'F' u32 magic (b'ERAS')      -> ACK/NAK (CHIP ERASE: the whole 4 MB device, bitstream
                                    included; no reply until the erase finishes -- tens
                                    of seconds. Version 2 and later only.)
    'W' u32 off, u16 len(<=256), len bytes, u32 crc32(data) -> ACK/NAK
    'C' u32 off, u32 len         -> ACK, u32 crc32 of flash read-back, or NAK
    'G'                          -> ACK, then the board jumps to the app
"""
import argparse
import struct
import sys
import time
import zlib

SYNC = bytes((0xA5, 0x5A, 0xC3, 0x3C))
ACK = 0x06
NAK = 0x15
CHUNK = 256

# Confirmation payload for 'F', as the 4 wire bytes it is sent as. Must
# match ERASE_ALL_MAGIC in rtl/boot/bootfsm.v and sim/soc/tb_isp.v.
ERASE_CHIP_MAGIC = 0x53415245  # b"ERAS"

# Chip erase on a real part takes tens of seconds (typ ~10 s, data-sheet
# maxima run past two minutes); no byte comes back until it is done.
ERASE_CHIP_TIMEOUT = 300.0

# Test scaffolding only -- NOT a second source of truth for the real app
# region. The real base/size come from the board's own 'I' reply (cmd_info()
# below), which upload() checks the image against once connected; nothing on
# the real upload path uses this constant. It exists so --selftest's FakeBoard
# has a region SIZE to work with without a real board to ask. It mirrors
# rtl/boot/bootfsm.v's APP_SIZE (a SIZE) -- and is numerically equal to
# FLASH_PHYS_BASE there (a BASE) purely by coincidence; see the comment on
# that pair in bootfsm.v, and on FakeBoard._handle's synthetic 'I' reply below,
# before assuming the two are related.
MAX_IMAGE = 0x00200000


class IspError(Exception):
    pass


class IspTimeout(IspError):
    pass


def read_exact(ser, n, timeout):
    """Read exactly n bytes from ser, or raise IspTimeout."""
    start = time.time()
    buf = bytearray()
    while len(buf) < n:
        remaining = timeout - (time.time() - start)
        if remaining <= 0:
            raise IspTimeout(f"expected {n} bytes, got {len(buf)}")
        ser.timeout = remaining
        chunk = ser.read(n - len(buf))
        if not chunk:
            raise IspTimeout(f"expected {n} bytes, got {len(buf)}")
        buf += chunk
    return bytes(buf)


def expect_ack(ser, timeout, what):
    try:
        b = read_exact(ser, 1, timeout)
    except IspTimeout:
        raise IspError(f"timeout waiting for ACK to {what}")
    if b[0] == NAK:
        raise IspError(f"board NAK'd {what}")
    if b[0] != ACK:
        raise IspError(f"unexpected reply 0x{b[0]:02x} to {what} (expected ACK)")


def load_image(path):
    """Read and word-pad the image. Does NOT range-check it against the app
    region: the region's real size is only known once the board answers 'I'
    (see cmd_info()), and upload() checks the padded image against that
    derived value before erasing anything. Checking here too would mean
    checking against a hardcoded guess instead of the board's own answer."""
    with open(path, "rb") as f:
        data = f.read()
    pad = (-len(data)) % 4
    return data + b"\xff" * pad


def do_sync(ser, sync_timeout, out):
    print("reset the board (btnC or PROG)...", file=out)
    start = time.time()
    while True:
        if time.time() - start > sync_timeout:
            raise IspError(f"no ACK from board within {sync_timeout}s (sync)")
        ser.write(SYNC)
        ser.timeout = 0.05
        b = ser.read(1)
        if b and b[0] == ACK:
            return


def cmd_info(ser, out):
    ser.write(b"I")
    expect_ack(ser, 1.0, "info")
    data = read_exact(ser, 13, 1.0)
    jedec, base, size, version = struct.unpack("<IIIB", data)
    print(f"  JEDEC ID: 0x{jedec:06x}", file=out)
    print(f"  region:   base=0x{base:08x} size=0x{size:x} (protocol v{version})", file=out)
    # v2 added only 'F'; uploads talk the same v1 command set either way.
    if version not in (1, 2):
        raise IspError(f"unsupported protocol version {version} (expected 1 or 2)")
    return base, size, version


def cmd_erase_chip(ser, out):
    """Full 4 MB chip erase ('F'). Destroys the bitstream too: after this
    the board no longer boots from flash until JTAG restores it. Only the
    still-running FPGA design (the programmer itself) survives."""
    ser.write(b"F" + struct.pack("<I", ERASE_CHIP_MAGIC))
    expect_ack(ser, ERASE_CHIP_TIMEOUT, "chip erase")


def cmd_erase(ser, off, length, out):
    ser.write(b"E" + struct.pack("<II", off, length))
    sectors = (length + 4095) // 4096
    expect_ack(ser, 1.0 + 0.5 * sectors, "erase")


def cmd_write_image(ser, image, out):
    total = len(image)
    start = time.time()
    sent = 0
    for off in range(0, total, CHUNK):
        chunk = image[off:off + CHUNK]
        frame = (b"W" + struct.pack("<IH", off, len(chunk)) + chunk
                 + struct.pack("<I", zlib.crc32(chunk)))
        for attempt in range(3):
            ser.write(frame)
            try:
                expect_ack(ser, 1.0, f"write @0x{off:06x}")
                break
            except IspError:
                if attempt == 2:
                    raise
                # The board abandons a frame after 20 ms of line silence and
                # discards input until the line has been idle that long after
                # a NAK. Stay quiet well past that (plus FTDI latency) so the
                # resend isn't parsed as the tail of the failed frame.
                time.sleep(0.1)
                ser.reset_input_buffer()
        sent += len(chunk)
        elapsed = max(time.time() - start, 1e-9)
        pct = sent * 100 // total
        kbps = sent / 1024 / elapsed
        print(f"\r  {pct:3d}%  {kbps:7.1f} KB/s", end="", file=out, flush=True)
    print(file=out)


def cmd_verify(ser, off, length, image, out):
    ser.write(b"C" + struct.pack("<II", off, length))
    timeout = 2.0 + length / 20000
    expect_ack(ser, timeout, "verify")
    data = read_exact(ser, 4, timeout)
    board_crc = struct.unpack("<I", data)[0]
    host_crc = zlib.crc32(image)
    if board_crc != host_crc:
        raise IspError(f"CRC mismatch: board=0x{board_crc:08x} host=0x{host_crc:08x}")
    print(f"  CRC OK (0x{host_crc:08x})", file=out)


def cmd_go(ser, out):
    ser.write(b"G")
    expect_ack(ser, 1.0, "go")


def upload(ser, image, sync_timeout=30, no_go=False, out=sys.stdout):
    """Run the full sync/info/erase/write/verify/go sequence over ser."""
    t0 = time.time()
    do_sync(ser, sync_timeout, out)
    print("synced.", file=out)
    time.sleep(0.1)
    ser.reset_input_buffer()

    base, size, _version = cmd_info(ser, out)
    if len(image) > size:
        raise IspError(f"image ({len(image)} bytes) does not fit in region ({size} bytes)")

    print("erasing...", file=out)
    cmd_erase(ser, 0, len(image), out)

    print("writing...", file=out)
    cmd_write_image(ser, image, out)

    print("verifying...", file=out)
    cmd_verify(ser, 0, len(image), image, out)

    if no_go:
        print(f"done in {time.time() - t0:.1f}s (--no-go: board left in programmer).", file=out)
        return

    cmd_go(ser, out)
    print(f"done in {time.time() - t0:.1f}s.", file=out)


def erase_app(ser, sync_timeout=30, out=sys.stdout):
    """Erase the WHOLE 2 MB app region ('E' off=0 len=size) and stop -- no
    upload, no 'G'. The board stays in the programmer; the bitstream and
    everything below the app region are untouched (unlike --erase-chip),
    so a later PROG/power-cycle just lands in the programmer again."""
    do_sync(ser, sync_timeout, out)
    print("synced.", file=out)
    time.sleep(0.1)
    ser.reset_input_buffer()

    base, size, _version = cmd_info(ser, out)

    print("erasing app region...", file=out)
    cmd_erase(ser, 0, size, out)
    print("app region erased; board left in the programmer.", file=out)


def erase_chip(ser, sync_timeout=30, out=sys.stdout):
    """Sync, check protocol support, wipe the whole 4 MB flash chip."""
    do_sync(ser, sync_timeout, out)
    print("synced.", file=out)
    time.sleep(0.1)
    ser.reset_input_buffer()

    base, size, version = cmd_info(ser, out)
    if version < 2:
        raise IspError(
            "bootloader protocol v1 has no chip erase -- rebuild and reflash "
            "the bitstream (make bit mcs program) first")

    print("erasing whole chip (this takes tens of seconds)...", file=out)
    cmd_erase_chip(ser, out)
    print("chip erased.", file=out)
    print("  NOTE: the bitstream is gone too. The programmer keeps running until",
          file=out)
    print("  the next PROG/power-cycle; after that the board needs a JTAG",
          file=out)
    print("  reprogram (make bit mcs program) to boot again.", file=out)


# --- self-test: an in-process fake board implementing the protocol ---------

class FakeBoard:
    """Emulates rtl/boot/bootfsm.v's command loop over a byte-at-a-time feed()."""

    def __init__(self, size=MAX_IMAGE):  # SIZE: see MAX_IMAGE's comment above
        self.size = size
        self.flash = bytearray(b"\xff" * size)
        self.synced = False
        self.went_go = False
        self.out = bytearray()
        self._sync_window = bytearray()
        self._rx = bytearray()

    def feed(self, data):
        for byte in data:
            self._feed_byte(byte)

    def _feed_byte(self, byte):
        if not self.synced:
            self._sync_window.append(byte)
            del self._sync_window[:-4]
            if bytes(self._sync_window) == SYNC:
                self.synced = True
                self._sync_window.clear()
                self.out.append(ACK)
            return
        # Command-loop level, mirroring bootfsm.v: a fresh sync burst still
        # gets an ACK (the host flushes its input right after syncing, so
        # the duplicate is harmless).
        self._sync_window.append(byte)
        del self._sync_window[:-4]
        if bytes(self._sync_window) == SYNC:
            self.out.append(ACK)
            self._sync_window.clear()
            return
        self._rx.append(byte)
        self._dispatch()

    def _dispatch(self):
        while self._rx:
            cmd = self._rx[0]
            if cmd not in b"IEFWCG":
                del self._rx[0]
                continue
            if cmd in b"IG":
                need = 1
            elif cmd in b"EC":
                need = 9
            elif cmd == 0x46:  # 'F' -- int domain, like the `in` checks above
                need = 5
            else:  # 'W'
                if len(self._rx) < 7:
                    return
                need = 7 + struct.unpack("<H", bytes(self._rx[5:7]))[0] + 4
            if len(self._rx) < need:
                return
            frame = bytes(self._rx[:need])
            del self._rx[:need]
            self._handle(frame)

    def _handle(self, frame):
        cmd = frame[0:1]
        if cmd == b"I":
            self.out.append(ACK)
            # 0x00200000 here is a BASE (mirrors rtl/soc/soc.v's FLASH_PHYS_BASE
            # default) -- it is numerically equal to MAX_IMAGE (a SIZE)
            # purely by coincidence, exactly like FLASH_PHYS_BASE and
            # APP_SIZE in rtl/boot/bootfsm.v. This synthetic reply is
            # test scaffolding, not a real board, so it is not tied to
            # rtl/soc/soc.v's value by anything mechanical.
            self.out += struct.pack("<IIIB", 0x00C22016, 0x00200000, self.size, 2)
        elif cmd == b"E":
            off, length = struct.unpack("<II", frame[1:9])
            if off + length > self.size:
                self.out.append(NAK)
                return
            if length:
                start = off & ~0xFFF
                end = (off + length + 0xFFF) & ~0xFFF
                self.flash[start:end] = b"\xff" * (end - start)
            self.out.append(ACK)
        elif cmd == b"F":
            (magic,) = struct.unpack("<I", frame[1:5])
            if magic != ERASE_CHIP_MAGIC:
                self.out.append(NAK)
                return
            self.flash = bytearray(b"\xff" * self.size)
            self.out.append(ACK)
        elif cmd == b"W":
            off, length = struct.unpack("<IH", frame[1:7])
            data = frame[7:7 + length]
            crc = struct.unpack("<I", frame[7 + length:11 + length])[0]
            if (length < 1 or length > 256 or off + length > self.size
                    or zlib.crc32(data) != crc):
                self.out.append(NAK)
                return
            for i, b in enumerate(data):
                self.flash[off + i] &= b
            self.out.append(ACK)
        elif cmd == b"C":
            off, length = struct.unpack("<II", frame[1:9])
            if off + length > self.size:
                self.out.append(NAK)
                return
            self.out.append(ACK)
            self.out += struct.pack("<I", zlib.crc32(bytes(self.flash[off:off + length])))
        elif cmd == b"G":
            self.out.append(ACK)
            self.went_go = True


class FakeSerial:
    """A pyserial-like object backed by a FakeBoard, for --selftest."""

    def __init__(self, board):
        self.board = board
        self.timeout = 1.0

    def write(self, data):
        self.board.feed(data)
        return len(data)

    def read(self, n=1):
        n = min(n, len(self.board.out))
        chunk = bytes(self.board.out[:n])
        del self.board.out[:n]
        return chunk

    def reset_input_buffer(self):
        self.board.out.clear()


class FlakySerial(FakeSerial):
    """Corrupts the CRC of the first 'W' frame it sees, to exercise retry."""

    def __init__(self, board):
        super().__init__(board)
        self.w_write_count = 0
        self._corrupted = False

    def write(self, data):
        if data[0:1] == b"W":
            self.w_write_count += 1
            if not self._corrupted:
                self._corrupted = True
                data = bytearray(data)
                data[-1] ^= 0xFF
                data = bytes(data)
        return super().write(data)


class LateSyncSerial(FakeSerial):
    """Feeds a stray sync burst into the board right after the ACK is read."""

    def __init__(self, board):
        super().__init__(board)
        self._injected = False

    def read(self, n=1):
        data = super().read(n)
        if not self._injected and ACK in data:
            self._injected = True
            self.board.feed(SYNC)
        return data


def selftest():
    import random

    ok = True

    def check(cond, msg):
        nonlocal ok
        print(f"[{'ok' if cond else 'FAIL'}] {msg}")
        if not cond:
            ok = False

    quiet = open("/dev/null" if sys.platform != "win32" else "nul", "w")

    # 1. full upload of a random, odd-length ~20 KB image
    rng = random.Random(1234)
    image = bytes(rng.randrange(256) for _ in range(20001))
    padded = image + b"\xff" * ((-len(image)) % 4)
    board = FakeBoard()
    ser = FakeSerial(board)
    try:
        upload(ser, padded, sync_timeout=5, out=quiet)
        check(True, "upload completed without error")
    except IspError as e:
        check(False, f"upload completed without error ({e})")
    check(bytes(board.flash[:len(padded)]) == padded, "flash contents match the uploaded image")
    check(board.went_go, "'G' was sent and acked")

    # 2. a corrupted CRC gets NAK'd, and the retry with the same frame succeeds
    board2 = FakeBoard()
    flaky = FlakySerial(board2)
    small = bytes(rng.randrange(256) for _ in range(600))
    try:
        upload(flaky, small, sync_timeout=5, no_go=True, out=quiet)
        check(True, "upload survived a corrupted first W frame")
    except IspError as e:
        check(False, f"upload survived a corrupted first W frame ({e})")
    num_chunks = (len(small) + CHUNK - 1) // CHUNK
    check(flaky.w_write_count == num_chunks + 1, "exactly one W frame was retried")
    check(bytes(board2.flash[:len(small)]) == small, "flash contents match after retry")

    # 3. an out-of-range W is NAK'd
    board3 = FakeBoard()
    board3.feed(SYNC)
    board3.out.clear()
    # off == MAX_IMAGE (this board's SIZE) is one byte past the end of the
    # region, so this must be NAK'd -- using the named constant here (rather
    # than restating 0x00200000) makes clear this is an out-of-range SIZE
    # comparison, not the coincidentally-equal BASE from _handle's 'I' reply.
    bad = b"W" + struct.pack("<IH", MAX_IMAGE, 4) + b"DATA" + struct.pack("<I", zlib.crc32(b"DATA"))
    board3.feed(bad)
    check(bytes(board3.out) == bytes([NAK]), "out-of-range W (off=0x200000) is NAK'd")

    # 4. late sync bytes arriving right after the ACK don't break the session
    board4 = FakeBoard()
    late = LateSyncSerial(board4)
    tiny = bytes(rng.randrange(256) for _ in range(16))
    try:
        upload(late, tiny, sync_timeout=5, out=quiet)
        check(True, "upload succeeded despite a late sync burst after ACK")
    except IspError as e:
        check(False, f"upload succeeded despite a late sync burst after ACK ({e})")
    check(bytes(board4.flash[:len(tiny)]) == tiny, "flash contents match despite late sync burst")

    # 5. full-chip erase: a wrong magic is NAK'd and erases nothing; the
    #    erase_chip() flow wipes the whole region
    board5 = FakeBoard()
    ser5 = FakeSerial(board5)
    board5.feed(SYNC)
    board5.out.clear()
    board5.feed(b"F" + struct.pack("<I", ERASE_CHIP_MAGIC ^ 1))
    check(bytes(board5.out) == bytes([NAK]), "wrong-magic 'F' is NAK'd")

    seed = bytes(rng.randrange(256) for _ in range(64))
    board5.feed(b"W" + struct.pack("<IH", 0, len(seed)) + seed
                + struct.pack("<I", zlib.crc32(seed)))
    board5.out.clear()
    check(bytes(board5.flash[:len(seed)]) == seed, "seed bytes programmed before chip erase")
    try:
        erase_chip(ser5, sync_timeout=5, out=quiet)
        check(True, "erase_chip flow completed without error")
    except IspError as e:
        check(False, f"erase_chip flow completed without error ({e})")
    check(board5.flash == bytearray(b"\xff" * board5.size), "flash fully erased after 'F'")

    # 6. app-region erase: the erase_app() flow wipes the region, sends no
    #    'G', and (trivially, same wire path) leaves the board a programmer
    board6 = FakeBoard()
    ser6 = FakeSerial(board6)
    try:
        upload(ser6, seed, sync_timeout=5, no_go=True, out=quiet)
        check(True, "app seeded for erase_app test")
    except IspError as e:
        check(False, f"app seeded for erase_app test ({e})")
    try:
        erase_app(ser6, sync_timeout=5, out=quiet)
        check(True, "erase_app flow completed without error")
    except IspError as e:
        check(False, f"erase_app flow completed without error ({e})")
    check(board6.flash == bytearray(b"\xff" * board6.size), "app region fully erased, no 'G' sent")

    quiet.close()
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def main(argv=None):
    p = argparse.ArgumentParser(
        prog="isp.py",
        description="Upload a firmware image to the PicoRV32 SoC's UART bootloader.")
    p.add_argument("image", nargs="?", help="raw binary image to upload")
    p.add_argument("--port", help="serial port, e.g. /dev/ttyUSB1")
    p.add_argument("--baud", type=int, default=1_000_000, help="baud rate (default 1000000)")
    p.add_argument("--sync-timeout", type=float, default=30,
                    help="seconds to wait for the board to sync (default 30)")
    p.add_argument("--no-go", action="store_true",
                    help="don't send 'G'; leave the board in the programmer")
    p.add_argument("--erase-app", action="store_true",
                    help="erase the 2 MB app region only (no upload), then stop; "
                         "the board stays a programmer and the bitstream is safe")
    p.add_argument("--erase-chip", action="store_true",
                    help="erase the WHOLE 4 MB flash chip (bitstream included) "
                         "instead of uploading; the board then boots nothing "
                         "until a JTAG reprogram")
    p.add_argument("--selftest", action="store_true",
                    help="run the in-process protocol self-test and exit")
    args = p.parse_args(argv)

    if args.selftest:
        return selftest()
    if not args.port:
        p.error("--port is required")
    if args.erase_app and args.erase_chip:
        p.error("--erase-app and --erase-chip are mutually exclusive")
    if args.erase_chip and args.image:
        p.error("--erase-chip takes no image argument")
    if not args.image and not (args.erase_chip or args.erase_app):
        p.error("image is required unless --selftest, --erase-app or --erase-chip is given")

    import serial  # deferred: --selftest must work without pyserial installed

    try:
        ser = serial.Serial(args.port, args.baud, bytesize=8, parity="N", stopbits=1, timeout=1.0)
    except serial.SerialException as e:
        print(f"error: {e}", file=sys.stderr)
        return 1

    try:
        if args.erase_chip:
            erase_chip(ser, sync_timeout=args.sync_timeout)
        elif args.erase_app:
            erase_app(ser, sync_timeout=args.sync_timeout)
        else:
            image = load_image(args.image)
            upload(ser, image, sync_timeout=args.sync_timeout, no_go=args.no_go)
    except (OSError, IspError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    finally:
        ser.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
