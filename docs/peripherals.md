# Peripherals

Everything below the CPU address decode: each block's registers, pins and quirks.

## Heap BRAM

`0x30000000`–`0x30007FFF` is a second, independent `rtl/bram.v` instance
(32 KB, the same module as the main BRAM in the [Memory map](memory-map.md), just instantiated again with its
own `sel`/`ready`), dedicated to the heap and nothing else — no code,
`.data`, `.bss` or stack is ever placed here. It is a separate block rather
than space carved out of the existing BRAM specifically so a runaway
allocator can only run into its own region's unmapped catch-all (and get
recorded by `BUSFAULT`), never corrupt `.data`/`.bss`/the stack.

`fw/sdk/picorv_soc/linker/picorv_soc.ld` bounds the whole region with
`_heap_start`/`_heap_end` (asserted at link time to match `HEAP_BASE` in the [Memory map](memory-map.md))
and defines no output section there — there is nothing to place at link
time, only runtime allocations. `fw/sdk/picorv_soc/syscalls/syscalls.c`
implements newlib-nano's `_sbrk()` as a bump allocator between those two
symbols, plus `_write()` routed to the UART driver so `printf()` works
too; both are opt-in per program via `picorv_executable()`'s `LIBC` flag
(`fw/sdk/cmake/picorv-sdk.cmake`). Every other program (blink, seg7, switches,
muldiv, st7789) stays fully freestanding, exactly as before.
`fw/examples/heap/` is the one example that turns `LIBC` on, demonstrating
`malloc()`/`free()` and `printf()` against this region.

**newlib-nano, not the vendor toolchain's bundled full newlib, and not
picolibc.** The Xilinx RISC-V GCC ships a `nano.specs` file but not the
actual `libc_nano.a`/`libnosys.a` archives it points at — linking against
it fails outright (`cannot find -lc_nano`). A real, working `rv32im`/
`ilp32` newlib-nano has to come from a toolchain built for exactly that
target: clone
[riscv-collab/riscv-gnu-toolchain](https://github.com/riscv-collab/riscv-gnu-toolchain)
and, from its root,

```
./configure --prefix=<anywhere> --with-arch=rv32im --with-abi=ilp32
make -j$(nproc)
```

(newlib is the default libc — a plain `make` builds it, and automatically
builds and merges in a matching `libc_nano.a`/`libnosys.a` for that exact
target too). Point `PICORV_NEWLIB_NANO` (env) or `-DNEWLIB_NANO_LIBDIR=...`
at the resulting `<prefix>/riscv32-unknown-elf/lib`; every other program
never needs this at all, since it never touches `LIBC`. `heap`/`slideshow`
(the two `LIBC` consumers) do **not** fall back to the main toolchain's
full newlib if it's left unset — `picorv_executable(... LIBC)` is a hard
`FATAL_ERROR` at configure time instead. That fallback existed once and
was deliberately removed: the toolchain's bundled full newlib's
`memcmp()` was caught hanging permanently on real hardware, called from
FatFs with a pointer offset that isn't a multiple of 4
(`BS_FilSysType32`'s fixed byte offset, 82) — it optimizes with
4-byte `lw`/`sw` without checking alignment first, which this SoC's
`CATCH_MISALIGN` picorv32 core traps as a bus error instead of silently
tolerating like most desktop CPUs would; since this is a bare core with
no misaligned-access trap emulation and the failing example never
unmasks IRQs, the trap just stalls the CPU forever with no fault
reported. newlib-nano's `memcmp()`/`memcpy()`/`memset()`/`strchr()`/
`strlen()` were each individually disassembled and confirmed to be plain
byte-at-a-time loops (`lbu`/`sb` only, never `lw`/`sw`), so this doesn't
affect them — but precisely because that was only checked for these five
functions, `LIBC` treats a missing newlib-nano as a hard error rather
than silently reintroducing a build known to be broken here. The prebuilt
"elf" release tarballs on that project's GitHub
releases page are **not** usable here even though they also target
`rv32im` — they're single-target hard-float builds, confirmed by their
link failing with `can't link double-float modules with soft-float
modules` against this soft-float target; building from source with the
flags above avoids that mismatch entirely.

picolibc was evaluated too (a from-scratch `.text`/`.data`/`.bss`
`malloc()`+`printf()` comparison, all three at `-Os`, same `rv32im`/
`ilp32` target): it beats the vendor toolchain's full newlib by a wide
margin, but only modestly beats a *properly built* newlib-nano overall,
and newlib-nano actually wins on `.bss` — the number that matters most
here, since that's what comes out of the 32 KB BRAM budget (`.text` is
free either way; it executes in place from the 2 MB flash window). Given
that and picolibc's added build-time cost (a vendored submodule, a
meson/ninja dependency), newlib-nano was kept as the simpler choice.

## GPIO

Every plain pin on the board is one block, `rtl/gpio.v`: the LEDs, the slide
switches, the buttons and the display's DC/RST pins. Each
pin has a direction, an output latch, a sampled input and an optional edge
interrupt, the way a microcontroller's GPIO port does. The instances differ only
in which pins can drive and whether the input is debounced:

| Instance | Base | Pins | Can drive | Input | IRQ |
|---|---|---|---|---|---|
| `LED` | `0x40020000` | 16: LD0–LD15 | all (reset: outputs) | as driven | — |
| `SWITCH` | `0x40020400` | 16 slide switches | none | debounced, 10 ms | 3, routed per core |
| `BUTTON` | `0x40020800` | 4: btnU/L/R/D (bit 0 = U, 1 = L, 2 = R, 3 = D) | none | debounced, 10 ms | 4, routed per core |
| `JA_GPIO` | `0x40021800` | 2: bit 0 `DC`, bit 1 `RST` of a display | all (reset: outputs) | as driven | — |

btnC is not one of these bits: it stays the CPU reset, wired directly in
`board/basys3/top.v`. Each block decodes a 64-byte window, the layout is the same
for all of them, and no register has a read side effect:

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x00` | `OUT` | RW | the output latch; a write replaces it |
| `+0x04` | `OUT_SET` | WO | `OUT \|= value` in one bus write; reads return `OUT` |
| `+0x08` | `OUT_CLR` | WO | `OUT &= ~value`; reads return `OUT` |
| `+0x0C` | `OUT_XOR` | WO | `OUT ^= value`; reads return `OUT` |
| `+0x10` | `IN` | RO | the pins: synchronised, and debounced on `SWITCH`/`BUTTON` |
| `+0x14` | `DIR` | RW | 1 = output; bits of pins that cannot drive read 0 and ignore writes |
| `+0x18` | `DIR_SET` | WO | `DIR \|= value`; reads return `DIR` |
| `+0x1C` | `DIR_CLR` | WO | `DIR &= ~value`; reads return `DIR` |
| `+0x20` | `IRQ_RISE` | RW | 1 = a rising edge on this pin sets its `IRQ_PEND` bit |
| `+0x24` | `IRQ_FALL` | RW | 1 = a falling edge on this pin sets its `IRQ_PEND` bit |
| `+0x28` | `IRQ_PEND` | RW1C | sticky per-pin edge flag; write 1 to clear |

The rest of the window reads 0 and ignores writes, and so do bits above the
block's width. The OUT group is the layout the old LED and display blocks had, so
code that wrote `OUT`/`OUT_SET`/`OUT_CLR`/`OUT_XOR` is unchanged.

**The aliases.** Changing one bit of a plain register is a read-modify-write:
three bus transactions, and if the other core changes a different bit of the
same block in between, one of the two changes is lost. `OUT_SET`/`OUT_CLR`/
`OUT_XOR` and `DIR_SET`/`DIR_CLR` do the modify in hardware, in the one cycle the
bus write is served, and only in the byte lanes `wstrb` enables. Two cores
changing different bits of one block in the same cycle lose neither change,
because the block's arbiter serves them one after the other.

**Direction is enforced in hardware.** Each instance names the pins that can ever
drive (`OE_MASK` in `rtl/soc.v`), and `DIR` cannot set any other bit: a pad that
is input-only on the board, a switch, cannot be turned into an output by a stray
write. The LED and display pins are outputs from reset, since their pads can only
be outputs. A block whose pins may all drive (the generic case, `DIR_RESET` 0) comes
up as inputs, high impedance. Reading `IN` of an output
pin gives back what is driven, three clocks after the write (the synchroniser), so
read `OUT` for the value just written.

**Debounce** is in hardware, not in firmware: on `SWITCH` and `BUTTON` each pin
runs through a 2-FF synchroniser and is then resampled every 10 ms
(`GPIO_SAMPLE_CYCLES` at 50 MHz). Only that sampling edge can change `IN` or set
an `IRQ_PEND` bit, so a bounce burst shorter than one sample period collapses to
at most one recorded transition; a real noise glitch that happens to land on the
sample instant is not filtered. The other instances have no debounce (the
synchroniser only).

**Pads.** The block never touches a pad: it gives `pins_o`, `pins_oe` and
`pins_i`, and `board/basys3/top.v` builds the pad. A pad that can both
drive and sample would be tri-state (`pad = oe ? o : Z`, the same idiom as the I2C
pair); the LED and display pads are plain outputs; the switch and button pads are plain inputs. Pins (Basys 3
master XDC, all LVCMOS33): `sw[0]`…`sw[15]` → V17 V16 W16 W17 W15 V15 W14 W13 V2
T3 T2 R3 W2 U1 T1 R2; `btnU btnL btnR btnD` → T18 W19 T17 U17.

**Interrupts.** A block's `irq` output is `|IRQ_PEND`, a level held until firmware
clears it. picorv32's external IRQ lines latch by default (`LATCHED_IRQ`): the core
clears the serviced bits on entry and then immediately ORs the live `irq` input
back in, so a level that is still high at that instant is re-latched before the
handler ever runs, producing one spurious dispatch per real event. `rtl/soc.v` sets
`.LATCHED_IRQ(32'h0000_0007)` so only the core-internal bits 0–2 (timer/ebreak/bus
error, genuinely one-cycle events) keep that latching behaviour; bits 3–31,
including `SWITCH` (3), `BUTTON` (4), `BUSFAULT` (5, below),
are true level-sensitive inputs that drop out of `irq_pending` the instant their
source clears. The consequence for firmware: a handler **must** clear the
`IRQ_PEND` bits it services before returning. On a level line an uncleared bit
doesn't produce a stray extra interrupt, it keeps the line asserted forever, and
the core re-enters the same handler immediately after `retirq`.

**Firmware.** `fw/sdk/hal/gpio/gpio.h` is the one driver for all of them. A *port*
call takes the block and a mask (`gpio_port_write(LED, v)`,
`gpio_port_dir(p, 0x0F, GPIO_OUT)`, `gpio_port_irq_config(SWITCH, mask,
GPIO_EDGE_BOTH)`), a *pin* call takes a `gpio_pin_t` naming one bit of one block
(`{ JA.gpio, DISP_GPIO_DC }`, say): `gpio_pin_set()`/`gpio_pin_clear()`/
`gpio_pin_write()`/`gpio_pin_toggle()`/`gpio_pin_read()`/`gpio_pin_mode()`. The
set/clear/toggle calls are single writes to the alias registers. `JA` is a
compound literal (`picorv_soc.h`), not a constant expression, so a pin built from
`JA.gpio` has to be a macro evaluated at each call site rather than a file-scope
`static const`: see `st7789.c`'s `K_DC`/`K_RST`. `fw/examples/switches/` is the interrupt-driven input demo.

## 7-segment display

`SEG7` (`0x40020C00`, `rtl/seg7.v`) drives the Basys 3's built-in 4-digit
display — the common-anode multiplexed kind: all four digits share the 8
segment cathode pins (A–G + DP, active low) and each digit has its own
anode pin (active low, driven on the board through PNP transistors). Only
one digit can be lit at a time, so the block scans them in hardware — 1 ms
per digit at 50 MHz (`SCAN_CYCLES`), i.e. each digit re-lights at 250 Hz.
Firmware writes one register and is done; there is no refresh loop, no scan
timer, no racing the display. What the block does *not* do is decide what a
digit looks like: it takes the raw segment pattern of every digit, and the
font is firmware's business (`fw/devices/seg7/`).

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DATA` | RW | one byte per digit, byte *n* = digit *n*, digit 0 = rightmost: bits `[8n+6:8n]` = segments A…G (bit 0 = A), bit `8n+7` = decimal point, 1 = lit. Reset value 0 = every digit dark |

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/seg7.en.svg"
</div>

Outputs are registered and reload only on a scan-strobe edge, so the
anode/cathode pair hits the pins cleanly and a `DATA` store shows up at the
next digit boundary (at most 1 ms later). The pads are active low, the
register is active high: the inversion is in the block. The bus side is
combinational and always ready, the same contract as the GPIO blocks
(`rtl/gpio.v`). Pins
(Basys 3 master XDC, all LVCMOS33): `seg_n[0]`…`seg_n[7]` (CA…CG, DP) →
W7 W6 U8 V8 U5 V5 U7 V7; `an_n[0]`…`an_n[3]` (AN0…AN3) → U2 U4 V4 W4.

Two layers of firmware sit on it. `fw/sdk/hal/seg7/seg7.h` is the raw
driver: `seg7_write()` / `seg7_read()` of the four bytes.
`fw/devices/seg7/seg7_display.h` is the display: `seg7_show_hex()`,
`seg7_show_dec()` (decimal 0–9999, saturating), `seg7_show_raw()` for your
own symbols built from `SEG7_SEG_A`…`SEG7_SEG_DP`, and `seg7_clear()`; the
0–F font table is in `seg7_display.c`. `fw/examples/seg7/` is a timer-driven
0–9999 decimal counter.

## SPI master (Pmod JA)

`SPI` (`0x40021000`, `rtl/spi_master.v`) is a memory-mapped SPI master wired
out to Pmod JA — unrelated to `spimemio` below, which is wired dedicated to
the onboard boot flash and its own XIP/bitbang modes. It talks to whatever
external SPI device (sensor, ADC, display, …) is plugged into JA. It only
ever shifts the SPI protocol itself (clock, data, chip select) — an
attached device's other control pins (e.g. a display's DC/RST) are plain
GPIO and live in a separate block; see [Display GPIO](#display-gpio-pmod-ja)
below.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DIV` | RW | clock divider: `SCK = clk / (2*(DIV+1))`. `DIV=0` → 25 MHz (`clk/2`, the same rate `spimemio` drives the boot flash at) |
| `+0x4` | `CTRL` | RW | bit0 `CPOL`, bit1 `CPHA` (standard SPI mode 0–3), bit2 `CS` (1 = assert chip select — drives the JA1 pin low); bits `[31:3]` read 0 |
| `+0x8` | `DATA` | RW | write: shift `wdata[7:0]` out MSB-first while shifting a byte in; **the bus stalls until the 8-bit transfer completes**, the same blocking contract `UART`'s `DATA` has for transmit. Read: pop one byte off the RX FIFO when it has one (a side effect), otherwise the last byte shifted in — the fallback is the only case the byte path ever hits, see below |
| `+0xC` | `STATUS` | RO | bit0 `BUSY` (engine shifting, TX FIFO undrained, or an `RXN` count outstanding), bits `[12:7]` TX FIFO byte count, bits `[21:16]` RX FIFO byte count, the rest read 0 |
| `+0x10` | `TXW` | W | queue 4 bytes into the TX FIFO, `wdata[7:0]` first (the memory order of a `lw`). **The store stalls until all 4 are queued** — instantly while the FIFO has room, otherwise until the engine drains |
| `+0x14` | `RXN` | W | clock `wdata[15:0]` more bytes in (`MOSI` held `0xFF` — a card's data dummy), pushing each onto the RX FIFO; **clears the RX FIFO first** so no stale byte can be read as this stream's payload. Returns immediately. **The engine only starts a byte when the RX FIFO has room for its response**, so a consumer that stalls (a flash cache miss costs hundreds of clocks) parks the stream instead of losing bytes — see below |
| `+0x18` | `RXW` | R | pop 4 bytes off the RX FIFO, first byte in `wdata[7:0]` (memory order). **The load stalls until 4 are queued**; a read past the `RXN` count stalls forever, so sub-word tails (an SD block's 2-byte CRC) go through `DATA` reads instead |

The block has two paths for one shift engine. The **byte path** (`DATA`,
plus `DIV`/`CTRL`) is for commands, token polls and status: a `DATA` write
blocks through its own 8-bit shift exactly as it always did, and its
response byte lands in the shift register only — never in the FIFO — so
`spi_transfer()`'s write-then-read behaves exactly as before. The
**burst path** (`TXW`/`RXN`/`RXW`) is for the hot loops (a display image,
an SD block read): the CPU queues bytes or starts a dummy receive, the
engine shifts unbroken at 16 clocks per byte with no gap at all (only a
CPU-sourced byte pays the one-cycle `DONE`), and the CPU feeds or drains a
32-byte LUT-RAM FIFO on each side. Two rules keep the paths correct
together, both enforced by the drivers (`fw/sdk/hal/spi/spi.h`), not by the
hardware: one path per CS window (a byte-path write issued while the burst
path is still streaming is not started by the hardware), and pops stay
within the `RXN` count. `STATUS.BUSY` is the test before dropping CS — a
deselect with bytes still queued would truncate the transfer.

The RX side needs that backpressure for a reason found the hard way: the
CPU is not an ideal consumer. It runs from flash through a cache, and a
miss on the single-bit flash costs a few hundred clocks, while the engine
clocks a byte every 16 and the FIFO holds 32. A first revision let the
engine run on regardless, dropped the bytes that did not fit and still
counted `RXN` down, so an SD block read ended with the consumer waiting in
`RXW` for bytes that no longer existed — on the board a hang at a different
word on every run (engine idle, count 0, a byte or two left queued). It
passed every simulation, because the testbench consumer never paused.
Now a byte starts only when its response will fit, `RXN` counts only bytes
that were really clocked, and the transmit burst (`TXW`) deliberately does
*not* wait on the RX FIFO: its responses have no consumer and are simply
dropped when it is full, so a display write can never stall on bytes nobody
reads. `RXW` returns bytes in memory order — the first byte clocked in is
`wdata[7:0]` — the mirror image of `TXW`.

**MOSI never changes on the edge the far end latches on.** The seamless
reload between FIFO bytes (below) loads the next byte's first bit at the end of
the previous byte. In SPI modes 0 and 2 (CPHA=0) that last edge is a shift edge,
where MOSI is meant to move. In modes 1 and 3 (CPHA=1, the display's) it is the
*sampling* edge, and loading there moves MOSI in the same clock as the edge the
panel latches the byte's last bit on -- no hold time at all, so which bit a
device sees depends on the pad delays of two outputs. The first revision did
exactly that; a testbench that read MOSI on the SCK edge showed it
(9992 mismatches in `simdual` mode 4) and the testbench was changed to read MOSI
half a clock early instead, which hid it, a mistake: the display then showed
colour distortion on the board (which is what a wrong last bit of every byte
looks like). Now, with CPHA=1, the next byte is staged and its first bit goes out
on the next *shift* edge, half a period later, the same moment the byte path
would have shifted it; MOSI keeps the last bit until then. `tb_spi_master`'s
hold monitor watches every test in all four modes for any MOSI change in the same
clock as a sampling edge, and `simdual` samples MOSI directly on the edge again.

CS is a plain software-managed bit (the same manual idea `spimemio`'s own
bitbang mode uses via `SPIMEM_CFG_CSB`), so a multi-byte transfer is
`CTRL |= CS; DATA = b0; rx0 = DATA; DATA = b1; rx1 = DATA; …; CTRL &= ~CS`.
Since the byte-path write itself blocks, there is no busy flag to poll for
it and no IRQ anywhere in this block. Internally, an
`IDLE → SHIFT → DONE → IDLE` state machine (see `rtl/spi_master.v`'s header
comment) latches the outgoing byte exactly once per transfer and asserts
`mem_ready` for exactly the one cycle `DONE` is reached, the same
one-cycle-transfer reasoning `rtl/soc.v`'s `BUSFAULT` section relies on;
FIFO- and `RXN`-sourced bytes skip `DONE` entirely and reload the shift
register on the previous byte's last edge.

Pins (Pmod JA bottom row, Digilent Pmod SPI / Type 2A order, all LVCMOS33):
`spi_cs_n` → J1 (JA1), `spi_mosi` → L2 (JA2), `spi_miso` → J2 (JA3),
`spi_sck` → G2 (JA4). `fw/sdk/hal/spi/spi.h` is the driver: `spi_init()`,
`spi_cs_select()`/`spi_cs_deselect()`, and `spi_transfer()` — every
function takes the `SPI_TypeDef *` instance to operate on (`JA.spi` or
`SPI1`) as its first argument, the same shape `fw/sdk/hal/gpio/gpio.h`
already uses for `SWITCH`/`BUTTON`.

## SPI master #2 (Pmod JB)

`SPI1` (`0x40021400`) is a second, independent instance of the exact same
`rtl/spi_master.v` block as `SPI` above — same register layout, same
`IDLE → SHIFT → DONE` shift engine, its own bus and its own CS bit —
wired out to Pmod JB instead of JA. Pins (Pmod JB bottom row, same
Digilent Pmod SPI / Type 2A order as JA, all LVCMOS33): `spi1_cs_n` → A14
(JB1), `spi1_mosi` → A16 (JB2), `spi1_miso` → B15 (JB3), `spi1_sck` → B16
(JB4). Driven through the same `fw/sdk/hal/spi/spi.h`, just passing `SPI1`
instead of `JA.spi`. There is no display on Pmod JB and no `JB_GPIO` block —
the only screen is on Pmod JA (see [Display GPIO](#display-gpio-pmod-ja)
below) — so `SPI1` is only ever used for the SD card
([SD card](#sd-card-pmod-jb-and-fatfs) below). JB7/JB8 carry the I2C master
below instead of being left free; JB9/JB10 are the only pins still free.

## I2C master (Pmod JB top row)

`I2C` (`0x40022000`, `rtl/i2c_master.v`) is a memory-mapped I2C master
wired out to Pmod JB's top row — unrelated to `SPI1` above, which owns
JB's bottom row for the SD card. It is a from-scratch port of the
*protocol* implemented by
[chance189/I2C_Master](https://github.com/chance189/I2C_Master) (START /
address / ACK-NACK / STOP bit-banging over open-drain SCL/SDA) onto this
SoC's own register/bus shape, not a line-for-line translation — that
reference exposes an async `req_trans`/`busy` handshake sized for one
specific sensor; this block instead follows `SPI`'s contract exactly: a
register access blocks the bus until the real I2C-bus action it requests
is complete, so firmware never polls a busy flag.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DIV` | RW | clock divider: each internal phase lasts `DIV+1` clk cycles; a bit period is 2 phases, so `SCL ≈ SYS_CLK_HZ / (2*(DIV+1))` while shifting |
| `+0x4` | `CTRL` | RW | bit0 `START` (self-clearing pulse: issues a START, or a repeated START if a transaction is already open — the write blocks until it's on the bus), bit1 `STOP` (same shape, issues a STOP), bit2 `NACK` (plain level — set before the *last* `DATA` read of a multi-byte read), bit3 `RXACK` (read-only — latched after every `DATA` *write*: 0 = the slave ACKed, 1 = it NACKed) |
| `+0x8` | `DATA` | RW | write: transmit a byte MSB-first, then sample the slave's ACK/NACK into `CTRL.RXACK`. Read: receive a byte MSB-first, driving ACK (or NACK if `CTRL.NACK` is set) on the 9th clock. **Either direction blocks the bus** for the whole 9-clock exchange — the one register here where a plain bus *read* has a hardware side effect, the same shape `UART`'s `DATA` already has for receive |
| `+0xC` | — | — | **Unmapped** — reserved for a future `STATUS`/IRQ register, deliberately not decoded (same convention as `SPI` `+0xC` above) |

SCL and SDA are true open-drain (`rtl/i2c_master.v` only ever drives a
line low or releases it, relying on an external pull-up to bring it
high) — there is no clock-stretching support, matching the ported
reference. A write transaction to an 8-bit-sub-address device is:

```c
i2c_start(I2C);
if (!i2c_write(I2C, (addr << 1) | 0)) goto no_device; // NACK: nothing answered
i2c_write(I2C, reg);
i2c_write(I2C, value);
i2c_stop(I2C);
```

Pins (Pmod JB top row, all LVCMOS33, weak on-chip `PULLUP` since the
Basys 3 has none of its own on the Pmod headers): `i2c_scl` → A15 (JB7),
`i2c_sda` → A17 (JB8) — JB9/JB10 are left free. `fw/sdk/hal/i2c/i2c.h` is
the driver: `i2c_init()`, `i2c_start()`/`i2c_stop()`, and
`i2c_write()`/`i2c_read()` — every function takes the `I2C_TypeDef *`
instance (just `I2C`, there is only one) as its first argument, the same
shape `spi.h` uses.

`fw/devices/mcp4725/mcp4725.h` drives an MCP4725 12-bit I2C DAC (default
address `0x60`, e.g. the Adafruit breakout) on top of `i2c.h`:
`mcp4725_write()` sends the device's Fast Mode Write command (two bytes,
no register byte — `C2/C1=00`, `PD1/PD0` power-down mode, `D11:D0` the
12-bit value) and returns whether it ACKed, at I2C fast mode (`DIV=62`,
~396.8 kHz — see [I2C master](#i2c-master-pmod-jb-top-row) above).

`fw/examples/audio_dac/` (`make isp APP=audio_dac`) plays a raw
12-bit/11.025 kHz mono PCM file off a FAT32 SD card (`SPI1`, Pmod JB
bottom row, same FatFs stack as [SD card](#sd-card-pmod-jb-and-fatfs)
below) out through the DAC — the two buses share Pmod JB (top row for
I2C, bottom row for SPI1) but are otherwise unrelated. The file is
streamed `K_CHUNK` (512 B, one FAT sector) at a time, since a couple of
minutes of audio at this format is well past either BRAM region;
each sample write is paced against the CPU cycle counter rather than a
timer IRQ, since `mcp4725_write()`'s own I2C transfer already takes most
of one 11025 Hz sample period. Turn an ordinary audio file into the
expected format with e.g. `ffmpeg -i in.mp3 -ar 11025 -ac 1 -f s16le
-acodec pcm_s16le out.raw`, then fold each signed 16-bit sample down to
unsigned 12-bit with `(sample + 32768) >> 4` and write the result as
little-endian `uint16_t`s to `AUDIO.BIN` in the SD card's root directory
(FatFs here is `FF_USE_LFN=0`, 8.3 short names only).

## Display GPIO (Pmod JA)

`JA_GPIO` (`0x40021800`) is a two-pin instance of the [GPIO](#gpio) block. It
exists for the display's non-SPI control pins that ride on the JA header, i.e. an
ST7789 display's DC (data/command select) and RST (hardware reset) lines: **not**
part of the SPI protocol `SPI` shifts, so they were pulled out of `spi_master.v`'s
`CTRL` register into their own block instead of overloading it. `SPI` and
`JA_GPIO` stay two separate hardware blocks at their own bases in `rtl/soc.v`, but
`picorv_soc.h` bundles both pointers as one `JA` handle (`JA.spi`, `JA.gpio`) since
Pmod JA is fully committed to this one display and there is no reason to thread the
two peripherals through software separately. Bit 0 is `DC`, bit 1 is `RST`: direct
levels, no inversion.

Pins: `JA_GPIO`'s `OUT` drives JA's top row, `ja_gpio_dc` → H1 (JA7),
`ja_gpio_rst` → K2 (JA8); JA9/JA10 are left free. The driver is the one
`fw/sdk/hal/gpio/gpio.h` above: `st7789.c` holds one `gpio_pin_t` per pin
(`K_DC`, `K_RST`) and calls `gpio_pin_set()`/`gpio_pin_clear()`.

`fw/examples/st7789/` drives a 240×240 ST7789 panel through
`fw/devices/st7789/st7789.h` — a plain-C port of a reference C++ driver (init
sequence, font table and row-buffer/flush strategy kept as-is; the `ISPI`/
`IGPIO`/`IClock` interfaces it used are dropped, since this driver only
ever talks to the one display hardwired to `JA.spi`/`JA.gpio` (Pmod JA), so
there is nothing to abstract over — `spi.h` itself still threads an
`SPI_TypeDef *` per call, to reach `SPI1` (Pmod JB, SD card only) too).
The example redraws the screen back-to-back with no delay
— a frame counter as the first line, so watching its climb rate shows how
fast one `clear()`/`print()`/`flush()` cycle runs at the configured SPI
clock.

`st7789_draw_image()` streams a full-screen 240×240 RGB565 frame (115200
bytes) straight to the panel via RAMWR's own auto-increment addressing,
but it needs the whole frame already sitting in memory — fine for the
example's own demo image, small enough to live in flash. A source that
can't hand over all 115200 bytes at once (see
[SD card slideshow](#sd-card-slideshow-pmod-ja--pmod-jb) below, reading
one off an SD card in small chunks) instead uses the lower-level pair
`st7789_draw_image()` is itself now built on: `st7789_image_begin()` sets
the address window and issues RAMWR once, then `st7789_image_write()` is
called as many times as needed (any chunk size) for a running total of
115200 bytes — the panel's own addressing, not the driver, tracks
position across calls, the same way it already silently did across
`st7789_draw_image()`'s and `st7789_flush()`'s internal per-chunk sends.

## SD card (Pmod JB) and FatFs

`fw/devices/sdspi/sdspi.h` is a block-device driver for an SD/SDHC/SDXC card
in SPI mode, hardwired to `SPI1` (Pmod JB) the same way `st7789.c` is
hardwired to `JA.spi`/`JA.gpio` — a singleton, since there is exactly one
card slot wired to this board. Unlike `st7789.c`, which relies on its caller to
`spi_init()` the bus first, `sdspi_init()` owns `spi_init(SPI1, ...)`
itself: the SD-over-SPI protocol mandates both the clock mode (CPOL=0/
CPHA=0) and a two-speed clock — ≤400 kHz for the reset/negotiation sequence
(`CMD0` → `CMD8` → `ACMD41` → `CMD58`, Physical Layer Simplified Spec
section 7), then whatever faster rate the caller asks for once the card is
up — so that is protocol, not application taste, and belongs in the driver.
`sdspi_read_block()`/`sdspi_write_block()` shift one 512-byte sector each,
transparently converting a plain sector number to whatever addressing the
card actually wants (SDHC/SDXC are block-addressed; SDSC needs the sector
number multiplied by 512 and an explicit `CMD16` block-length of 512 during
init) — the one difference `sdspi_init()` resolves once so nothing above it
has to. MMC cards and SD ver1 cards (no `CMD8` response) are not supported.

`sdspi.h` only knows sectors, not filesystems. `fw/devices/vendor/fatfs/` is
[FatFs](https://elm-chan.org/fsw/ff/00index_e.html) R0.16, vendored
unmodified (`ff.c`/`ff.h`/`diskio.h`) the same way `rtl/vendor/`/
`sim/vendor/` hold unmodified upstream RTL — a generic FAT12/16/32 module
that never touches hardware itself. `fw/devices/sdspi/` supplies the two
pieces FatFs expects a project to provide, alongside `sdspi.h`/`sdspi.c`
themselves: `ffconf.h` (FatFs's stock config, with three settings changed
for this board — 8-bit `FF_CODE_PAGE` 437 instead of 932, `FF_FS_TINY=1`
to share one 512 B sector window across the whole filesystem instead of
giving every open `FIL` its own, and `FF_FS_NORTC=1` since this SoC has no
RTC to source `get_fattime()` from — see the file for the reasoning
behind each) and `diskio.c` (the `disk_status()`/`disk_initialize()`/
`disk_read()`/`disk_write()`/`disk_ioctl()` glue calling straight through
to `sdspi_init()`/`sdspi_read_block()`/`sdspi_write_block()` for the one
physical drive this board has). A program that wants FatFs adds
`diskio.c` and `fw/devices/vendor/fatfs/ff.c` as explicit `SOURCES` (neither
is part of `picorv-devices`, unlike `sdspi.c` itself, since FatFs is a
much heavier dependency only some programs want); `ffconf.h` is found
automatically since `fw/devices/sdspi/` is already on picorv-devices'
include path. `ff.c` is a generic library, not written for a freestanding
target, so it calls `memcpy()`/`memset()`/`memcmp()`/`strchr()`/
`strlen()` freely — [the slideshow example](#sd-card-slideshow-pmod-ja--pmod-jb)
below is the second `LIBC` consumer after `fw/examples/heap/`, linking
newlib-nano for exactly those five symbols (see
[Heap BRAM](#heap-bram) for how `LIBC` resolves nano and why there's no
fallback).

**Bring-up note: a library not written for a bare core can hang on a
misaligned pointer.** `check_fs()` calls `memcmp(fs->win + 82, "FAT32   ",
8)` to check the FAT32 signature at its fixed boot-sector offset (82,
never a multiple of 4). The toolchain's bundled *full* newlib — linked
here before `LIBC` was changed to require nano outright — has a
`memcmp()` that compares 4 bytes at a time via `lw` without ever checking
pointer alignment first, on the general RISC-V assumption that a
misaligned load either works or gets transparently emulated. Neither is
true on this bare picorv32 core: `CATCH_MISALIGN` traps it as a bus error
(see `BusError_IRQn` above) instead, and with no OS-level emulation and
no `IRQ_EnableIRQ()` call in this example, that trap just stalls the CPU
forever with nothing reported over UART — indistinguishable from a dead
SPI bus except that it reproduced 100% of the time at that exact call,
not intermittently like the voltage issue below. newlib-nano's
implementation is a plain byte-at-a-time loop instead, with no such
hazard. If a *library* call hangs completely silently right after
hardware you've been debugging starts working, suspect an alignment
assumption the library made for a "normal" target, not the hardware.

**Bring-up note: an underpowered card looks like a protocol bug.** A
breadboard SD breakout module's onboard AMS1117 regulator expects a 5 V
input (common on modules meant for 5 V Arduino boards) — fed the Pmod's
3.3 V instead, it had too little headroom to reach its rated output and
sagged to ~2.4 V, below the ~2.7 V an SD card needs. The symptom wasn't a
clean failure: `CMD0`/`CMD8` would succeed, then `ACMD41`/`CMD58` would
time out, or vice versa, with the exact failure point varying between
otherwise-identical runs — which is what pointed at hardware rather than
`sdspi.c` itself (a real logic bug doesn't change behavior between runs of
unchanged code). If a card negotiates a wildly different amount before
failing across repeated runs, check the actual voltage reaching it before
suspecting the driver.

## SD card slideshow (Pmod JA + Pmod JB)

`fw/examples/slideshow/` ties the SD card and the ST7789 display together
in one program: it reads `img0.raw`..`img9.raw` (240×240 RGB565, raw,
exactly `st7789_draw_image()`'s wire format — 115200 bytes each) off a
FAT32 card via [`sdspi.h`/FatFs](#sd-card-pmod-jb-and-fatfs) above and puts
each one on the panel through `fw/examples/st7789/`'s display driver (see
[Display GPIO](#display-gpio-pmod-ja) above). It walks the root directory once
at startup with `f_opendir()`/`f_readdir()`, noting which of the ten expected
names are actually present, then loops through them forever with a fixed delay
between frames.

A full frame is 115200 bytes, but neither BRAM region — the main one
(`.data`/`.bss`/stack) or the dedicated heap one — is even as large as *one*
frame (32 KB and 32 KB; see [Memory map](memory-map.md#memory-map) and
[Heap BRAM](#heap-bram)), so a frame is never held in memory at all. One
`f_read()` of the whole file into `SDSPI_DISPLAY_SINK` (`sdspi.h`: a pointer
value that is not memory) makes the SD driver move every 512-byte block from the
card's SPI FIFO to the display's by a [DMA](dma-design.md) channel, with
`st7789_stream_begin()`/`st7789_stream_end()` keeping the panel selected for data
around it. Reading and drawing are one overlapped pass on one core, the CPU only
handling each block's token and CRC: **39 ms a frame**, the core about 6% busy
(the rest it waits for the DMA channel). The image must be a whole number of
sectors; a file that is not is skipped with a message.

The two SPI buses run entirely independently and never interact: `JA.spi`/
`JA.gpio` (Pmod JA) for the display, driven directly by this example the
same way `fw/examples/st7789/` does; `SPI1` (Pmod JB) for the card,
entirely owned by `sdspi_init()` inside `f_mount()` (see
[`sdspi.h`/FatFs](#sd-card-pmod-jb-and-fatfs) above). This example never
touches `SPI1` directly, only the FatFs API.

## UART

`UART` (`0x40000000`, `rtl/vendor/simpleuart.v`) sits at the bottom of the
peripheral region rather than sharing `spimemio`'s address block the way the
upstream picosoc reference map does (there, UART sits at spimemio+4/+8,
interleaved with the flash config register):

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DIV` | RW | clock divider: a bit is `DIV + 2` clocks, so `SYS_CLK_HZ / baud - 2` |
| `+0x4` | `DATA` | RW | write: transmit one byte; read: received byte, or `0xFFFFFFFF` if none is waiting |
| `+0x8` | — | — | **reserved for a future `STATUS` register — deliberately not decoded** |

`+0x8` is left out of `rtl/soc.v`'s decode on purpose: `reg_div_sel` and
`reg_dat_sel` only claim `+0x0` and `+0x4`, so an access to `+0x8` — like
every other offset inside UART's 1 KB slot — falls through to `unmapped_sel`
and is caught by `BUSFAULT` (IRQ 5, see [Bus fault recorder](#bus-fault-recorder)) instead of quietly reading zero.
That was the whole reason UART got its own base — under the old shared
layout, adding `STATUS` would have meant wedging a third register into
spimemio's block and interleaving the two peripherals further.
A read-loudly fault on the not-yet-implemented register is preferable to a
silent, always-zero one that looks like a real value.

## Bus fault recorder

`BUSFAULT` (`0xE000ED00`, IRQ 5, `rtl/busfault.v`) is not a GPIO
instance — it has no debounce and nothing to sample — but it is decoded like
every other peripheral: a 16-byte exact-size window at the top of the map:

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `ADDR` | RO | the address of the first unclaimed bus access since the last clear |
| `+0x4` | `INFO` | RO | bit 0 = that access was a write; bit 1 = it was an instruction fetch |
| `+0x8` | `PEND` | RW1C | bit 0 = a fault is recorded (`ADDR`/`INFO` valid); bit 1 = overflow — another fault arrived while bit 0 was still set |

`irq` is `|PEND`, same as the GPIO blocks' `|IRQ_PEND`. **First fault wins:** while bit 0 is set,
a further fault only sets the overflow bit and leaves `ADDR`/`INFO` alone —
the first stray access is the one worth knowing about, not whichever one
happened to land last. Set-wins-over-clear applies here exactly as it does to
the GPIO blocks' `IRQ_PEND`: a fault landing the same cycle software writes the W1C
clear is not lost.

The one thing this block depends on that the GPIO blocks do not: its `fault`
input must be asserted for **exactly one clock per faulting transaction**, or
a single stray access could be double-counted as an overflow. `rtl/soc.v`
guarantees this by deriving the strobe from its own `mem_ready`
(`unmapped_sel && mem_ready`) rather than the raw address decode — see the
comment beside that wire for why picorv32's registered `mem_valid` makes that
exactly one cycle. `sim/tb_busfault.v` (`make simbusfault`) proves the
consequence directly: a single fault leaves the overflow bit clear.

`BUSFAULT->PEND` is sticky across the bootloader-to-app jump and is
deliberately **not** cleared by `SystemInit()` — see the comment there
(`fw/sdk/picorv_soc/system/system.c`): a fault the boot ROM
caused is real information an app should see, not something to paper over.
`make simisp` confirms the bootloader itself causes zero unmapped accesses,
so this never fires in practice.

## IPC block

The inter-core block (`0x40030000`, `rtl/ipc.v`, IRQ 6 and 7, shared by both
cores behind its own `rtl/arb2.v`) is what the two tiles talk through; the
design rationale, the two API layers built on it and the ownership model are
in [Dual-core design](dual-core-design.md), and the drivers in
`fw/sdk/hal/ipc/ipc.h`. Its registers, as built:

| Offset | Register | Access | Function |
|---|---|---|---|
| `+0x000` | `CORE_ID` | RO | `0` or `1`: the core reading it |
| `+0x100 + 4n` | `LOCK[n]`, n = 0..15 | RW | read: 1 = **acquired by this read**, 0 = already held (by either core, so not recursive); write: release |
| `+0x140` | `LOCK_STATUS` | RO | bit n = lock n held |
| `+0x144` | `LOCK_OWNER` | RO | bit n = owner of lock n (`0`/`1`), 0 while free |
| `+0x148` | `LOCK_ERR` | RW1C | bit n = released by a core that did not hold it |
| `+0x200` | `FIFO_ST` | RO / W1C | bit 0 `RX_VLD` (my RX holds data), 1 `TX_RDY` (the other RX is not full), 2 `TX_OVF` (sticky), 3 `RX_UDF` (sticky), 13:8 `RX_LVL` (0..32) |
| `+0x204` | `FIFO_WR` | WO | push one word into the **other** core's RX FIFO |
| `+0x208` | `FIFO_RD` | RO | pop one word from **my** RX FIFO (0 if empty) |
| `+0x20C` | `FIFO_IE` | RW | bit 0: IRQ 6 (my RX not empty) enable |
| `+0x300` | `DB_SET` | WO | OR the written mask into the **other** core's `DB_PEND` |
| `+0x304` | `DB_PEND` | RO / W1C | my pending doorbell bits |
| `+0x308` | `DB_IE` | RW | my doorbell IRQ mask: IRQ 7 = `\|(DB_PEND & DB_IE)` |
| `+0x400` | `CORE1_ENTRY` | RW, core0 only | where core1 jumps after its boot-ROM stub |
| `+0x404` | `CORE1_RUN` | RW, core0 only | bit 0: 1 = core1 released; read bit 1 `STOPPING`: a stop is pending |
| `+0x408` | `C1_STATUS` | RW, core1 only | bit 0 `started`, written by the core1 stub; reads 0 while core1 is held |
| `+0x500` | `IRQ_ROUTE` | RW, core0 only, until locked | bits 1:0 switch (IRQ 3), 3:2 button (IRQ 4), each `{core1, core0}`; reset `0x5` (both to core0) |
| `+0x600 + 4d` | `ACCESS[d]`, d = 0..9 | RW, core0 only, until locked | bits 1:0 `{core1, core0}`: who may use peripheral d; reset `01` (core0 only) |
| `+0x680` | `ACCESS_LOCK` | W, sticky, core0 only | write 1: freezes `ACCESS` and `IRQ_ROUTE` until reset |

**Ownership model.** Every peripheral the CPU can reach (all of the table
above except the IPC block itself) is owned by the access mask: `ipc_setup()`
writes `ACCESS[d]` for each peripheral (UART 0, LED 1, switches 2, buttons 3,
7-segment 4, SPI/JA 5, SPI1/JB 6, JA-GPIO 7, I2C 8, `SPICFG` 9 — the `DEV_*`
values in `ipc.h`), locks the assignment, and starts core1. After reset every
peripheral is core0's, so a program that never calls `ipc_setup()` behaves
exactly like the single-core SoC. The mask is **enforced in the uncore,
before the peripheral's arbiter** (`rtl/soc.v`, "Peripheral ownership"): an
access by a core the mask does not allow never touches the peripheral and
never waits for the other core — it is acknowledged like an unmapped access
(reads return 0, writes are dropped) and recorded in that core's own
`BUSFAULT`. The IPC block and the mailbox RAM are always open to both cores.
Because the decision is made from the registers on every access, revoking
core1's bit takes effect for its next access to that peripheral — one already
in flight is let finish, the same rule as the stop handshake below.

**Refusals inside the block.** The IPC block refuses with `err` (which
`rtl/soc.v` ORs into that tile's `ext_unmapped`, so the access is acknowledged
and the requesting core's BUSFAULT records it): a write by core1 to any of the
core0-only registers, a write by core0 to `C1_STATUS`, and any offset in the
4 KB window that is no register (an unimplemented IPC offset faults like an
undecoded offset in any other peripheral slot, not a silent zero). Writes to
read-only registers, reads of `FIFO_WR`/`DB_SET` (0), and writes to
`ACCESS`/`IRQ_ROUTE` after `ACCESS_LOCK` are ignored without a fault.

**One access at a time, and that is the whole synchronisation story.** The
block serves exactly one bus transaction per cycle and every transaction
completes in the cycle it is granted, so a `LOCK[n]` read tests and sets in
one indivisible step — the one atomic operation a CPU without atomic
instructions has. Core1's side follows its reset: while `CORE1_RUN` is 0 it
holds no lock (its locks are released, so a lock held when core0 stopped it
cannot stay stuck), `started` reads 0, and an access from it has no effect.

**Stopping core1 is a handshake.** `CORE1_RUN <- 0` takes effect only once no
shared arbiter is serving core1 an unfinished transaction (a UART/SPI/I2C
data write waiting for its byte): until then `CORE1_RUN` reads bit 0 = 0,
bit 1 = 1 (`STOPPING`), core1 finishes the transaction in flight and starts
no new one, and core0's `core1_stop()` waits for it with a timeout. Writing
`CORE1_RUN <- 1` while `STOPPING` withdraws the request. The stop itself
releases core1's locks and clears its RX FIFO, `DB_PEND`, `FIFO_IE`, `DB_IE`
and sticky FIFO flags, once — words and doorbell bits core0 sends while core1
is held survive until it runs.

## DMA engine

`0x40040000` (`rtl/dma.v`, 256 bytes, open to both cores, `IRQ 8`). Four
channels; the design, the rules a user must keep and the verification are in
[DMA engine](dma-design.md), the driver in `fw/sdk/hal/dma/dma.h`. Word accesses
only (a write without all four byte strobes is ignored). Channel *n* at
`0x20*n`:

| Offset | Register | Access | Meaning |
|---|---|---|---|
| `+0x00` | `SRC` | RW | source address, word aligned |
| `+0x04` | `DST` | RW | destination address, word aligned |
| `+0x08` | `CNT` | RW | words to move; while the channel runs it reads the words still to go. 0 is a transfer of nothing: `START` finishes it at once |
| `+0x0C` | `CTRL` | RW | bit 0 `START` (write 1; reads 0), bit 1 `SRC_INC`, bit 2 `DST_INC` (address += 4 per word), bits [5:3] `TREQ_SEL` (0 none, 1 JA SPI TX has room, 2 JA SPI RX holds a word, 3 SPI1 TX room, 4 SPI1 RX word; 5..7 reserved: never ready), bit 6 `IRQ_EN`, bit 7 `CHAIN_EN`, bits [9:8] `CHAIN_TO`, bit 11 `ABORT` (write 1 while running; reads 0). Everything but `START`/`ABORT` is accepted only while the channel is idle |
| `+0x10` | `STATUS` | RO | bit 0 `BUSY`, bit 1 `DONE` (every word moved), bit 2 `ERR` (an access was refused or the channel aborted), bit 8 `OWNER` (1 = started by core 1). `DONE`/`ERR` stay until the next `START` |

Global: `+0x80` `INTR` (RW1C, bit *n* = channel *n* finished with `IRQ_EN`),
`+0x84` `ACTIVE` (RO, bit *n* = channel *n* running).

The engine reaches the two SPI blocks' `TXW`/`RXW` and the mailbox RAM, nothing
else, and acts with the peripheral ownership of the core that started the
channel. An access it may not make is refused (the channel stops with `ERR`,
nothing reaches the peripheral, no bus fault). Each SPI block exports two
data-request levels for it, from its FIFO counters: TX has room for a whole
`TXW` word (`tx_used <= 28`), RX holds a whole `RXW` word (`rx_used >= 4`).
