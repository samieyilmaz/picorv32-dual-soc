# In-system programming

The app reaches the board only over the Basys 3's USB-UART, through the
bootloader -- never over JTAG:

```
make isp PORT=/dev/ttyUSB1                # builds firmware, uploads build/fw/blink.bin
make isp APP=switches PORT=/dev/ttyUSB1   # uploads build/fw/switches.bin
make ispclear PORT=/dev/ttyUSB1           # erase the 2 MB app region only, no upload
make ispwipe PORT=/dev/ttyUSB1            # erase the WHOLE 4 MB chip (see below)
```

Press **btnC** (or **PROG**) when `tools/isp.py` asks. The tool erases,
programs and CRC-verifies the app region, then tells the board to start the new
app.

**App-only erase.** `make ispclear` (`isp.py --erase-app`) erases the whole
2 MB app region over the ordinary `E` command and stops -- no upload, no
`G`. The board stays a programmer and the bitstream is untouched, so a later
PROG/power-cycle just lands in the programmer again (LD14 blinking, erased
app). The inverse of `make isp`, without anything taking its place.

**Full-chip erase.** `make ispwipe` (protocol v2's `F` command, confirmed by
a four-byte magic) issues a real SPI chip-erase (`0xC7`) and wipes the whole
4 MB device — **the bitstream included**. The running programmer survives
until the next PROG/power-cycle, so an app can still be re-uploaded with
`make isp` without JTAG; but once the board reconfigures, it boots nothing
until `make bit mcs program` restores the bitstream. That is the point: a
blank-slate/recovery path that needs no Vivado session beyond the one that
flashed the original bitstream. The erase takes tens of seconds on the real
part; `isp.py` allows five minutes before giving up.

**Boot sequence.** No CPU is involved in booting: the hardware ISP
bootloader (`rtl/bootfsm.v`, [design](boot-fsm-design.md)) holds both tiles
in reset while it owns the UART and the flash bit-bang, and listens for 2 s
with LD14 lit. The rate is the FSM's `UART_DIV=48` at 50 MHz — a bit is
`DIV+2` clocks, so 1 Mbaud, the rate `isp.py` opens its port at:

- if the sync bytes `A5 5A C3 3C` arrive, it ACKs and serves the protocol below;
- if nothing arrives, it reads the app's first word at flash `0x201000`. An
  erased region keeps it in the programmer (LD14 blinks); otherwise it
  releases the tiles and core 0 enters the **trampoline** — the whole boot
  ROM, 8 KB of block RAM whose contents, `build/fw/trampoline.hex`, are
  baked in at synthesis (so a trampoline change needs `make bit`) — which
  reads the FSM's BOOTFLAG/BOOTENTRY and jumps to the app's
  `Reset_Handler` at `0x08001000`.

**How it writes flash.** The PC only speaks UART; the flash chip is wired to
the FPGA alone. The bootloader drives the flash pins itself by bitbanging
`spimemio`'s config register at `0x40023C00`: with bit 31 clear, software sets
CS/CLK/MOSI directly and reads MISO back, so no extra RTL is needed. It never
reads through the flash window, so `flash_cache` is still empty when the app
starts and cannot hold stale lines. It never writes the flash status register
either, which could clear the Quad-Enable bit the FPGA's SPIx4 configuration
load depends on.

**Safety.** Every erase, write and read offset is relative to the app region
and range-checked against its 2 MB, so the bitstream below flash `0x200000`,
bootloader included, cannot be touched over UART. The one deliberate
exception is `F`: a full-chip erase that is explicit, magic-confirmed, and
destructive by design (see above). A failed upload leaves the
board in the programmer. JTAG (`make bit mcs program` -- bitstream only)
remains the recovery path
and the way to change the RTL or the bootloader. `0x200000` here is the same
+2 MB bias described in the [Memory map](memory-map.md), not a separate number for the wire protocol to
drift out of sync with.

**Wire protocol.** One upload, as the host and the board see it:

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/isp.en.svg"
</div>

The details: Integers are little-endian, ACK is `0x06`, NAK is `0x15`,
CRCs are zlib CRC32, and offsets are relative to the app region
(physical = `0x200000 + off`):

| Cmd | Request | Reply |
|---|---|---|
| `I` | — | ACK, u32 JEDEC ID, u32 base `0x200000`, u32 size `0x200000`, u8 version 2 |
| `E` | u32 off, u32 len | ACK once every 4K sector overlapping the range is erased |
| `F` | u32 magic `ERAS` | ACK once the whole 4 MB chip is erased (v2 only; NAK on any other magic) |
| `W` | u32 off, u16 len (1–256), data, u32 crc32(data) | ACK once programmed |
| `C` | u32 off, u32 len | ACK, u32 crc32 of the flash read back |
| `G` | — | ACK, then jump to the app — unless the app region reads erased (the same canary check the boot timeout makes), in which case the board stays an LD14-blinking programmer instead of parking the core on erased flash |

Version 2 added only `F`; every other command is byte-identical to version 1,
and `isp.py` still talks to a version-1 bootloader for uploads (it refuses
`--erase-chip` against one).

A bad range or length, a CRC mismatch, set block-protect bits, or a 20 ms gap
inside a frame gets a NAK. The board then discards input until the line has
been quiet for 20 ms, and the tool waits 100 ms before resending, so a damaged
frame can never be parsed as commands. A sync sequence is ACKed again from the
command loop, so the tool can also pick up a board that is already waiting.
