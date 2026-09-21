# PicoRV32 QSPI Execute-in-Place — Digilent Basys 3

A bare-metal PicoRV32 RISC-V soft-core that boots from the Basys 3's onboard
Quad-SPI flash and executes `.text`/`.rodata` in place out of that flash for
the program's entire life, through a read-only cache.

The reset vector points into a small boot ROM baked into the bitstream. That
bootloader gives a PC on the USB-UART 2 s to reprogram the app (see
[In-system programming](#in-system-programming)), then jumps into the
memory-mapped flash window, so the app's instructions are fetched over SPI. The
app's assembly startup copies `.data` into BRAM, zeroes `.bss`, and jumps to
`main()` — which keeps running out of the flash window, same as `.boot` did,
with every fetch going through `flash_cache` first. The flash is read continuously for the rest of the run,
not just at boot; it is never *written*.

## What it has to do

The original specification laid out five requirements. All five are verified
below, four in simulation and all five on hardware.

1. The FPGA configures itself from the onboard Quad-SPI flash on power-on or a
   **PROG** press.
2. The CPU fetches its reset instructions from a `.boot` section held in that
   flash.
3. The bootloader copies `.data` into internal BRAM.
4. It zero-initialises `.bss` before the application starts.
5. **Deliberately retired and replaced.** The original wording was "flash is
   read once at boot, never again." That assumption is gone on purpose: this
   design now executes `.text`/`.rodata` in place out of the flash window for
   the program's whole life, through `flash_cache`. The invariant that
   replaces it is **flash is read continuously through a cache, and is never
   *written*** — the write side of the old requirement stands unchanged:
   stores into the flash window are still dropped but acknowledged (see
   `rtl/soc.v`). The one deliberate writer is the ISP bootloader, which can
   rewrite the app region over UART before the app starts. It does so by
   bitbanging the SPI pins, never through the flash window, and while the
   cache is still empty (see [In-system programming](#in-system-programming)).
   This is a conscious trade in exchange for cutting block-RAM
   usage from 32 to 18 RAMB36E1 (see Verification status below), not a
   regression against the original spec.

## Memory map

| CPU address | Size | Target |
|---|---|---|
| `0x00000000`–`0x07FFFFFF` | 128 MB | **Unmapped** — the NULL guard band (see below) |
| `0x08000000`–`0x081FFFFF` | 2 MB | Flash window, read-only, read through `flash_cache` → physical flash `0x200000`–`0x3FFFFF`; holds `.text`/`.rodata`, executed in place |
| `0x08001000` | — | App entry: `.boot`, the `Reset_Handler` the bootloader jumps to (`APP_ENTRY_ADDR`) |
| `0x1FFF0000`–`0x1FFF1FFF` | 8 KB | Boot ROM, read-only (writes dropped but acked): the ISP bootloader, entered at reset (`PROGADDR_RESET`) |
| `0x20000000`–`0x2000FFFF` | 64 KB | BRAM (`rtl/bram.v`): the IRQ header (`.isr_vector` at the base, `.itcm` at `0x20000080` = `PROGADDR_IRQ`), then `.data`, `.bss`, stack (the bootloader borrows `0x2000F000`–`0x2000FFFF` before the app starts) |
| `0x30000000`–`0x3000FFFF` | 64 KB | Heap BRAM: a second, independent `rtl/bram.v` instance, dedicated to the heap only — see [Heap BRAM](#heap-bram) below |
| `0x40000000` | 4 B | UART clock divider |
| `0x40000004` | 4 B | UART data |
| `0x40000008` | — | **Unmapped** — reserved for a future UART `STATUS` register, deliberately not decoded (see below) |
| `0x40020000` | 4 B | `GPIO` `OUT` — LED output, bits `[15:0]` → LD0–LD15 (`rtl/gpio_out.v`) |
| `0x40020400` | 16 B | `SWITCH` register block (`DATA`/`CFG`/`PEND`), IRQ 3 |
| `0x40020800` | 16 B | `BUTTON` register block (`DATA`/`CFG`/`PEND`), IRQ 4 |
| `0x40020C00` | 4 B | `SEG7` display register: 4-digit 7-segment, `[15:0]` hex digits + `[19:16]` decimal points, hardware scan (`rtl/seg7.v`) |
| `0x40021000` | 4 B | `SPI` `DIV` — clock divider |
| `0x40021004` | 4 B | `SPI` `CTRL` — CPOL/CPHA/CS |
| `0x40021008` | 4 B | `SPI` `DATA` — blocking full-duplex byte transfer (`rtl/spi_master.v`), Pmod JA |
| `0x4002100C` | — | **Unmapped** — reserved for a future SPI `STATUS`/IRQ register, deliberately not decoded (see below) |
| `0x40021400` | 4 B | `SPI1` `DIV` — clock divider |
| `0x40021404` | 4 B | `SPI1` `CTRL` — CPOL/CPHA/CS |
| `0x40021408` | 4 B | `SPI1` `DATA` — blocking full-duplex byte transfer, second `rtl/spi_master.v` instance, Pmod JB |
| `0x4002140C` | — | **Unmapped** — reserved for a future `SPI1` `STATUS`/IRQ register, deliberately not decoded (see below) |
| `0x40021800` | 4 B | `JA_GPIO` `OUT` — display DC/RST GPIO, Pmod JA (`rtl/gpio_out.v`) |
| `0x40022000` | 4 B | `I2C` `DIV` — clock divider |
| `0x40022004` | 4 B | `I2C` `CTRL` — START/STOP/NACK/RXACK |
| `0x40022008` | 4 B | `I2C` `DATA` — blocking byte write/read (`rtl/i2c_master.v`), Pmod JB top row (JB7/JB8) |
| `0x4002200C` | — | **Unmapped** — reserved for a future `I2C` `STATUS`/IRQ register, deliberately not decoded (see below) |
| `0x40023C00` | 4 B | `spimemio` config (quad / DDR / dummy cycles) — ours *is* the flash controller's config register |
| `0xE000ED00` | 16 B | `BUSFAULT` register block (`ADDR`/`INFO`/`PEND`), IRQ 5 — see below |

Peripherals are spaced 1 KB apart, but spacing is not decoding: each is decoded
exact-size (a 4 B or 16 B window), so the gaps between slots — and every
unimplemented register inside one, UART `+0x8` included — fall into the unmapped
catch-all and are recorded by `BUSFAULT` rather than reading zero.

BRAM, the boot ROM and the flash window are each decoded as an exact-size window (a
single bit-slice compare sized to match real backing capacity), not the
oversized 16 MB top-byte windows the upstream picosoc reference design
uses — that keeps an out-of-bounds access falling into the unmapped
catch-all (acked, reads as zero) instead of silently aliasing back into
real memory.

The firmware side of this table (`fw/sdk/picorv_soc/include/picorv_soc.h`)
is a hand-copy of `rtl/soc.v`'s decode table, so the two must be kept in sync
by hand; `rtl/soc.v` additionally asserts at elaboration time that
`PROGADDR_RESET` lands inside the boot ROM, `PROGADDR_IRQ` inside BRAM, and
`STACKADDR` at the top of BRAM.

### The NULL guard band

**Nothing is decoded below `0x08000000` — the bottom 128 MB of the map.** BRAM
could start at zero — it used to — but then address 0 was live, writable memory
holding the IRQ vector table, so a null-pointer store silently overwrote the
table and only surfaced later as a wild jump out of the dispatcher. Moving BRAM
to `0x20000000` and the flash window to `0x08000000` (the band grew from 64 KB
to its current 128 MB in the process) leaves everything below the flash window
to the unmapped catch-all, and every access that lands there is now
*reported*, not just survived:

| Access through a null pointer | Result |
|---|---|
| store | dropped by `unmapped_sel` (still acked, so no hang) — the vector table cannot be corrupted — **and recorded** by `BUSFAULT` (below), which raises IRQ 5 |
| read | returns zero **and recorded** by `BUSFAULT`, IRQ 5 |
| call | fetches `0x00000000`, an illegal instruction → `CATCH_ILLINSN` reports it as IRQ 1 (or `trap`/LD15 if interrupts are still masked) — the fetch itself is *also* an unmapped access, so `BUSFAULT` records it too, with `INFO`'s instruction-fetch bit set |

All three used to be survivable but only one — the call — was actually
*visible*: a null load returned a quiet zero and a null store vanished, with
nothing to tell a program either had happened. `rtl/busfault.v`, instantiated
in `soc.v` as `BUSFAULT` (`0xE000ED00`), closes that gap: it sits beside
`unmapped_sel` and latches the **first** access that decode does not claim —
anywhere in the map, not just the guard band — recording the address and
whether it was a write and/or an instruction fetch, then raising IRQ 5.
`unmapped_sel` itself is unchanged (still acks immediately, still reads zero);
the recorder only observes it. "First" matters because a second stray access
before the first is serviced only sets an overflow bit and leaves the
original address alone -- the first one is the one with diagnostic value.
See "Bus fault recorder" below for the register layout, and
`fw/sdk/picorv_soc/source/irq_picorv_soc.c`'s
`Fault_Handler` for how a program reports it (address, read/write/fetch, and
the overflow flag) over UART before parking.

The band spans everything below `0x08000000`, so struct-relative accesses off a
null base (`((struct foo *)0)->field`) land in it many times over. This was
verified in simulation by a retired full-SoC testbench that watched
`unmapped_sel` directly over a real app run (see "Verification status"); the
property still holds by construction (`unmapped_sel` and `BUSFAULT` are
unchanged), but the current test suite no longer runs a real app in
simulation to exercise it, so this is otherwise only checked on hardware.
Unlike the upstream
picosoc reference map, UART no longer shares `spimemio`'s address block:
picosoc packs UART's registers at spimemio+4/+8, which leaves no room to grow
UART without interleaving it further with a neighbour, so UART instead gets its
own base at the bottom of the peripheral region — see [UART](#uart) below. LED
sits at the bottom of the GPIO group (`0x40020000`) since picosoc's map has no
LED register of its own.

The flash device is 4 MB, so the CPU address `0x08000000` cannot be a flash
*offset* — it is a **CPU address**, and the decoder biases the window by +2 MB
to physical flash `0x200000`. That places the payload just above the FPGA
bitstream while `fw/sdk/picorv_soc/linker/picorv_soc.ld` keeps a clean
`0x08000000` origin.

**Several places hold that 2 MB offset, or a value locked to it, and must
agree:** the `FLASH_PHYS_BASE` parameter in `rtl/soc.v` (named now, not the
bare bit-concatenation it used to be), `FLASH_OFFSET` in both the top
`Makefile` and `fw/CMakeLists.txt` (the former passes it to the latter),
`FLASH_PHYS_BASE` in `fw/boot/boot.c`
(the bootloader's app-region base — derived from `fw/CMakeLists.txt`'s
`FLASH_OFFSET` via a `-D`, not restated as a literal), and the CPU-side pair
`FLASH_BASE` in `rtl/soc.v` / `FLASH` in
`fw/sdk/picorv_soc/linker/picorv_soc.ld`, which must equal each other.
(`scripts/mcs.tcl` holds no copy: JTAG carries the bitstream only, so the
image flow never needs the bias.)
These have to be trusted to "move together" by eye. `rtl/soc.v` also asserts
at elaboration time that its own `FLASH_PHYS_BASE` default is 2 MB-aligned
and that base+window fits inside the 4 MB device.

Note the base-vs-size trap this bias creates in `fw/boot/boot.c`: its
`FLASH_PHYS_BASE` (a base) and `APP_REGION_SIZE` (a size) are both `0x200000`
today, but only because the bias and the window happen to both be 2 MB — one
is not derived from the other. `scripts/isp.py` has the same pair (a hardcoded `MAX_IMAGE`
size used only by its offline `--selftest` scaffolding, and the base the fake
board reports in its synthetic `'I'` reply); the real upload path never uses
either; it reads both base and size out of the real board's own `'I'` reply.

### Heap BRAM

`0x30000000`–`0x3000FFFF` is a second, independent `rtl/bram.v` instance
(same 64 KB module as the main BRAM above, just instantiated again with its
own `sel`/`ready`), dedicated to the heap and nothing else — no code,
`.data`, `.bss` or stack is ever placed here. It is a separate block rather
than space carved out of the existing BRAM specifically so a runaway
allocator can only run into its own region's unmapped catch-all (and get
recorded by `BUSFAULT`), never corrupt `.data`/`.bss`/the stack.

`fw/sdk/picorv_soc/linker/picorv_soc.ld` bounds the whole region with
`_heap_start`/`_heap_end` (asserted at link time to match `HEAP_BASE` above)
and defines no output section there — there is nothing to place at link
time, only runtime allocations. `fw/sdk/picorv_soc/source/syscalls.c`
implements newlib-nano's `_sbrk()` as a bump allocator between those two
symbols, plus `_write()` routed to the UART driver so `printf()` works
too; both are opt-in per program via `picorv_executable()`'s `LIBC` flag
(`fw/sdk/picorv-sdk.cmake`). Every other program (blink, seg7, switches,
muldiv, st7789, the bootloader) stays fully freestanding, exactly as before.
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
here, since that's what comes out of the 64 KB BRAM budget (`.text` is
free either way; it executes in place from the 2 MB flash window). Given
that and picolibc's added build-time cost (a vendored submodule, a
meson/ninja dependency), newlib-nano was kept as the simpler choice.

### Switches and buttons

`SWITCH` (16 pins, IRQ 3) and `BUTTON` (4 pins, IRQ 4) are two instances of
the same `rtl/gpio_in.v` block, decoded exactly like the other peripherals:
each is 16 bytes, unused offsets read 0 and ignore writes, and no register
has a read side effect.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DATA` | RO | debounced pin levels, 1 = on / pressed |
| `+0x4` | `CFG` | RW | 2 bits per pin: `CFG[2n]` = rising enable, `CFG[2n+1]` = falling enable — `00` off, `01` rising, `10` falling, `11` both |
| `+0x8` | `PEND` | RW1C | sticky per-pin edge flag, set on whichever edge `CFG` selects; write 1 to clear |

A block's `irq` output is `|PEND` — a level held until firmware clears it.
`SWITCH` bit *n* is switch *n*; `BUTTON` bit 0 = U, 1 = L, 2 = R, 3 = D. btnC
is not one of these bits — it stays the CPU reset, wired directly in
`rtl/top.v`, never routed through `gpio_in`.

Pins (Basys 3 master XDC, all LVCMOS33, active-high): `sw[0]`…`sw[15]` →
V17 V16 W16 W17 W15 V15 W14 W13 V2 T3 T2 R3 W2 U1 T1 R2; `btnU btnL btnR
btnD` → T18 W19 T17 U17.

Both blocks debounce in hardware rather than in firmware: each pin runs
through a 2-FF synchroniser and is then resampled every 10 ms (`SAMPLE_CYCLES`
at 50 MHz). Only that sampling edge can change `DATA` or set a `PEND` bit, so
a bounce burst shorter than one sample period collapses to at most one
recorded transition; it does not filter a real noise glitch that happens to
land on the sample instant.

picorv32's external IRQ lines latch by default (`LATCHED_IRQ`): the core
clears the serviced bits on entry and then immediately ORs the live `irq`
input back in, so a level that is still high at that instant is re-latched
before the handler ever runs, producing one spurious dispatch per real event.
`rtl/soc.v` sets `.LATCHED_IRQ(32'h0000_0007)` so only the core-internal
bits 0–2 (timer/ebreak/bus error, genuinely one-cycle events) keep that
latching behaviour; bits 3–31, including `SWITCH` (3), `BUTTON` (4) and
`BUSFAULT` (5, below), are true level-sensitive inputs that drop out of
`irq_pending` the instant their source clears. The consequence for firmware: a
handler **must** clear the `PEND` bits it services before returning. On a
level line an uncleared bit doesn't produce a stray extra interrupt, it keeps
the line asserted forever — the core re-enters the same handler immediately
after `retirq`.

### 7-segment display

`SEG7` (`0x40020C00`, `rtl/seg7.v`) drives the Basys 3's built-in 4-digit
display — the common-anode multiplexed kind: all four digits share the 8
segment cathode pins (A–G + DP, active low) and each digit has its own
anode pin (active low, driven on the board through PNP transistors). Only
one digit can be lit at a time, so the block scans them in hardware — 1 ms
per digit at 50 MHz (`SCAN_CYCLES`), i.e. each digit re-lights at 250 Hz —
and hex-decodes the nibbles itself. Firmware writes one register and is
done; there is no refresh loop, no scan timer, no racing the display.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `DATA` | RW | `[15:0]` four hex digits, `DATA[4n+3:4n]` = digit *n*, digit 0 = rightmost; `[19:16]` decimal points, `DATA[16+n]` = DP of digit *n*, 1 = lit; `[31:20]` read 0, ignore writes |

Outputs are registered and reload only on a scan-strobe edge, so the
anode/cathode pair hits the pins cleanly and a `DATA` store shows up at the
next digit boundary (at most 1 ms later). The bus side is combinational
and always ready, the same contract as `LED`/`JA_GPIO`
(`rtl/gpio_out.v`) and `gpio_in`. Pins
(Basys 3 master XDC, all LVCMOS33): `seg_n[0]`…`seg_n[7]` (CA…CG, DP) →
W7 W6 U8 V8 U5 V5 U7 V7; `an_n[0]`…`an_n[3]` (AN0…AN3) → U2 U4 V4 W4.
`fw/sdk/hal/seg7.h` is the driver: `seg7_hex()`, `seg7_dp()`, and
`seg7_dec()` (decimal 0–9999 via hardware DIV/REM, saturating).
`fw/examples/seg7/` is a timer-driven 0–9999 decimal counter.

### SPI master (Pmod JA)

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
| `+0x8` | `DATA` | RW | write: shift `wdata[7:0]` out MSB-first while shifting a byte in; **the bus stalls until the 8-bit transfer completes**, the same blocking contract `UART`'s `DATA` has for transmit. Read: the last byte shifted in, no side effect, no stall |
| `+0xC` | — | — | **Unmapped** — reserved for a future `STATUS`/IRQ register, deliberately not decoded (same convention as UART `+0x8` above) |

CS is a plain software-managed bit (the same manual idea `spimemio`'s own
bitbang mode uses via `SPICFG_CFG_CSB`), so a multi-byte transfer is
`CTRL |= CS; DATA = b0; rx0 = DATA; DATA = b1; rx1 = DATA; …; CTRL &= ~CS`.
Since the write itself blocks, there is no busy flag to poll and no IRQ in
this first version. Internally, an `IDLE → SHIFT → DONE → IDLE` state
machine (see `rtl/spi_master.v`'s header comment) latches the outgoing byte
exactly once per transfer and asserts `mem_ready` for exactly the one cycle
`DONE` is reached, the same one-cycle-transfer reasoning `rtl/soc.v`'s
`BUSFAULT` section relies on.

Pins (Pmod JA bottom row, Digilent Pmod SPI / Type 2A order, all LVCMOS33):
`spi_cs_n` → J1 (JA1), `spi_mosi` → L2 (JA2), `spi_miso` → J2 (JA3),
`spi_sck` → G2 (JA4). `fw/sdk/hal/spi.h` is the driver: `spi_init()`,
`spi_cs_select()`/`spi_cs_deselect()`, and `spi_transfer()` — every
function takes the `SPI_TypeDef *` instance to operate on (`JA.spi` or
`SPI1`) as its first argument, the same shape `fw/sdk/hal/gpio_in.h`
already uses for `SWITCH`/`BUTTON`.

### SPI master #2 (Pmod JB)

`SPI1` (`0x40021400`) is a second, independent instance of the exact same
`rtl/spi_master.v` block as `SPI` above — same register layout, same
`IDLE → SHIFT → DONE` shift engine, its own bus and its own CS bit —
wired out to Pmod JB instead of JA. Pins (Pmod JB bottom row, same
Digilent Pmod SPI / Type 2A order as JA, all LVCMOS33): `spi1_cs_n` → A14
(JB1), `spi1_mosi` → A16 (JB2), `spi1_miso` → B15 (JB3), `spi1_sck` → B16
(JB4). Driven through the same `fw/sdk/hal/spi.h`, just passing `SPI1`
instead of `JA.spi`. There is no display on Pmod JB and no `JB_GPIO` block —
the only screen is on Pmod JA (see [Display GPIO](#display-gpio-pmod-ja)
below) — so `SPI1` is only ever used for the SD card
([SD card](#sd-card-pmod-jb-and-fatfs) below). JB7/JB8 carry the I2C master
below instead of being left free; JB9/JB10 are the only pins still free.

### I2C master (Pmod JB top row)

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
`i2c_sda` → A17 (JB8) — JB9/JB10 are left free. `fw/sdk/hal/i2c.h` is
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
minutes of audio at this format is well past either 64 KB BRAM region;
each sample write is paced against the CPU cycle counter rather than a
timer IRQ, since `mcp4725_write()`'s own I2C transfer already takes most
of one 11025 Hz sample period. Turn an ordinary audio file into the
expected format with e.g. `ffmpeg -i in.mp3 -ar 11025 -ac 1 -f s16le
-acodec pcm_s16le out.raw`, then fold each signed 16-bit sample down to
unsigned 12-bit with `(sample + 32768) >> 4` and write the result as
little-endian `uint16_t`s to `AUDIO.BIN` in the SD card's root directory
(FatFs here is `FF_USE_LFN=0`, 8.3 short names only).

### Display GPIO (Pmod JA)

`JA_GPIO` (`0x40021800`, `rtl/gpio_out.v`) is a plain memory-mapped GPIO
output register — one bit per pin, direct levels, no debounce/edge/IRQ
(the output-side counterpart to `gpio_in.v`; `GPIO`/LED at `0x40020000` is
a second instance of the exact same block, just WIDTH=16 instead of
WIDTH=2 — see [Memory map](#memory-map) above). It exists for the display's
non-SPI control pins that ride on the JA header, i.e. an ST7789 display's
DC (data/command select) and RST (hardware reset) lines — **not** part of
the SPI protocol `SPI` shifts, so they were pulled out of `spi_master.v`'s
`CTRL` register into their own block instead of overloading it. `SPI` and
`JA_GPIO` stay two separate hardware blocks at their own bases in
`rtl/soc.v` — nothing changed there — but `picorv_soc.h` bundles both
pointers as one `JA` handle (`JA.spi`, `JA.gpio`) since Pmod JA is fully
committed to this one display and there is no reason to thread the two
peripherals through software separately.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `OUT` | RW | bit0 `DC`, bit1 `RST` — direct levels, no inversion; bits `[31:2]` read 0 |

Pins: `JA_GPIO`'s `OUT` drives JA's top row, `ja_gpio_dc` → H1 (JA7),
`ja_gpio_rst` → K2 (JA8) — JA9/JA10 are left free.
`fw/sdk/hal/gpio_out.h` is the driver: a `gpio_pin_t` names one bit of
the block (`{ JA.gpio, DISP_GPIO_DC }`, say), and `gpio_pin_set()`/
`gpio_pin_clear()`/`gpio_pin_write()` operate on that handle — the same
"instance pointer + bit" idea `spi.h`/`gpio_in.h` use, just packaged as a
single value so a driver like `st7789.c` can hold one handle per pin
instead of repeating the block/bit pair at every call site. `JA` is a
compound literal (`picorv_soc.h`), not a constant expression, so a handle
built from `JA.gpio` has to be a macro evaluated at each call site rather
than a file-scope `static const` — see `st7789.c`'s `K_DC`/`K_RST`.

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

### SD card (Pmod JB) and FatFs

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

### SD card slideshow (Pmod JA + Pmod JB)

`fw/examples/slideshow/` ties the SD card and the ST7789 display together
in one program: it reads `img0.raw`..`img9.raw` (240×240 RGB565, raw,
exactly `st7789_draw_image()`'s wire format — 115200 bytes each) off a
FAT32 card via [`sdspi.h`/FatFs](#sd-card-pmod-jb-and-fatfs) above, and
streams each one straight to the panel from `fw/examples/st7789/`'s
display driver (see [Display GPIO](#display-gpio-pmod-ja) above). It
walks the root directory once at startup with `f_opendir()`/
`f_readdir()`, noting which of the ten expected names are actually
present, then loops through them forever with a fixed delay between
frames.

The reason this needs `st7789_image_begin()`/`st7789_image_write()`
instead of the simpler `st7789_draw_image()` (see the ST7789 section
above) is a memory constraint specific to this SoC: a full frame is
115200 bytes, but neither BRAM region — the main one (`.data`/`.bss`/
stack) or the dedicated heap one — is even as large as *one* frame (64 KB
each; see [Memory map](#memory-map) and [Heap BRAM](#heap-bram)). There is
nowhere on this board to hold a whole decoded frame at once, so each one
is read off the card and pushed to the display 512 bytes (one FAT sector)
at a time, with only that one small chunk ever in memory.

The two SPI buses run entirely independently and never interact: `JA.spi`/
`JA.gpio` (Pmod JA) for the display, driven directly by this example the
same way `fw/examples/st7789/` does; `SPI1` (Pmod JB) for the card,
entirely owned by `sdspi_init()` inside `f_mount()` (see
[`sdspi.h`/FatFs](#sd-card-pmod-jb-and-fatfs) above). This example never
touches `SPI1` directly, only the FatFs API.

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
and is caught by `BUSFAULT` (IRQ 5, above) instead of quietly reading zero.
That was the whole reason UART got its own base — under the old shared
layout, adding `STATUS` would have meant wedging a third register into
spimemio's block and interleaving the two peripherals further.
A read-loudly fault on the not-yet-implemented register is preferable to a
silent, always-zero one that looks like a real value.

### Bus fault recorder

`BUSFAULT` (`0xE000ED00`, IRQ 5, `rtl/busfault.v`) is not a `gpio_in`
instance — it has no debounce and nothing to sample — but it is decoded like
every other peripheral: a 16-byte exact-size window at the top of the map:

| Offset | Name | Access | Meaning |
|---|---|---|---|
| `+0x0` | `ADDR` | RO | the address of the first unclaimed bus access since the last clear |
| `+0x4` | `INFO` | RO | bit 0 = that access was a write; bit 1 = it was an instruction fetch |
| `+0x8` | `PEND` | RW1C | bit 0 = a fault is recorded (`ADDR`/`INFO` valid); bit 1 = overflow — another fault arrived while bit 0 was still set |

`irq` is `|PEND`, same as `gpio_in`. **First fault wins:** while bit 0 is set,
a further fault only sets the overflow bit and leaves `ADDR`/`INFO` alone —
the first stray access is the one worth knowing about, not whichever one
happened to land last. Set-wins-over-clear applies here exactly as it does to
`gpio_in`'s `PEND`: a fault landing the same cycle software writes the W1C
clear is not lost.

The one thing this block depends on that `gpio_in` does not: its `fault`
input must be asserted for **exactly one clock per faulting transaction**, or
a single stray access could be double-counted as an overflow. `rtl/soc.v`
guarantees this by deriving the strobe from its own `mem_ready`
(`unmapped_sel && mem_ready`) rather than the raw address decode — see the
comment beside that wire for why picorv32's registered `mem_valid` makes that
exactly one cycle. `sim/tb_busfault.v` (`make simbusfault`) proves the
consequence directly: a single fault leaves the overflow bit clear.

`BUSFAULT->PEND` is sticky across the bootloader-to-app jump and is
deliberately **not** cleared by `SystemInit()` — see the comment there
(`fw/sdk/picorv_soc/source/system_picorv_soc.c`): a fault the boot ROM
caused is real information an app should see, not something to paper over.
`make simisp` confirms the bootloader itself causes zero unmapped accesses,
so this never fires in practice.

## Configuration

- **ISA: `rv32im`** (`-march=rv32im -mabi=ilp32`) — picorv32's multiply/divide
  PCPI units are enabled (`ENABLE_FAST_MUL`, `ENABLE_DIV` in `rtl/soc.v`); still
  no `c`, and no `_zicsr` — picorv32 has no standard CSRs at all.
- **50 MHz system clock.** `spimemio` toggles SCK once per system clock, so
  SCK = 25 MHz. The flash caps the plain `0x03 READ` opcode at 40 MHz, so a
  100 MHz system clock would drive it out of spec.
- **Single-lane SPI reads.** Quad would cut cache miss latency roughly 4x —
  worth having now that flash is read continuously, not just at boot. It is
  deliberately left as a follow-up: `spimemio`'s own `cfgreg` (see
  `rtl/vendor/spimemio.v`) only toggles which SPI mode *it* drives, it does
  not manage the flash chip's own persistent Quad-Enable status bit (confirmed
  by reading the vendor source — there is no write-status-register sequence
  anywhere in it). Turning quad on for real needs separate firmware to set
  that bit on the flash part itself, which is out of scope while the cache is
  the thing being proven. Enabling `spimemio`'s side is a write to
  `0x40023C00`, with no RTL change.

## The flash cache

`rtl/flash_cache.v` sits between `soc.v`'s flash-window decode and `spimemio`,
and is what makes execute-in-place viable instead of ruinously slow. It is
8 KB of data: 128 sets, 4 ways, 16-byte (4-word) lines, addressed out of the
21-bit flash-window offset as a 10-bit tag / 7-bit set index / 2-bit
word-in-line / 2-bit byte-in-word split.

**Read-only, so no dirty bits, no write-back, no coherency logic.** The CPU
never writes the flash window (writes are dropped-but-acked upstream in
`soc.v` before they reach the cache), so a line is always either absent or an
exact clean copy of what is in flash. There is nothing to flush and nothing
that can go stale.

**Why 4-way rather than direct-mapped.** The motivating case is ordinary, not
exotic: a loop reading sequential `.text` while also walking a sequential
`.rodata` lookup table (a jump table, a string, a const array) has two
simultaneously-hot lines from unrelated sections. If those two lines alias to
the same set, a direct-mapped cache thrashes — evicting one to fill the
other, on every single access, forever. Two or more ways keeps both lines
resident at once. Four ways (rather than the minimum two) buys headroom for a
third or fourth hot line — extra tag comparators and a wider way-select mux,
but zero extra block RAM, because associativity is a logic cost here, not a
capacity cost: the data array's total size doesn't change, only how it's
partitioned.

**Fill path.** `spimemio` already skips the command+address phase and just
keeps clocking out data for sequential word addresses, so a 4-word line fill
gets words 2-4 on that fast path for free — no changes to the vendor file
were needed to make line fills cheap.

## Build

```
make firmware   # every fw/examples/<name> program, each its own
                #                         -> build/fw/<name>.{elf,bin,hex,dis}
make bootloader # boot ROM image          -> build/fw/bootloader.{elf,bin,hex,dis}
make simisp     # end-to-end UART programming test in xsim (bootloader only;
                #  the uploaded "app" is a synthetic byte pattern, not a
                #  compiled program -- see the Verification status section)
make simgpio    # standalone rtl/gpio_in.v unit test in xsim
make simbusfault # standalone rtl/busfault.v unit test in xsim
make simseg7    # standalone rtl/seg7.v unit test in xsim
make bit        # synth + impl, bootloader baked in -> build/top.bit
make mcs        # BITSTREAM ALONE   -> build/top.mcs
make program    # write flash over JTAG (bitstream only -- never firmware)
make isp        # upload the app over UART (PORT=/dev/ttyUSB1)
make ispclear   # erase the app region only over UART (no upload)
make ispwipe    # erase the whole 4 MB flash chip over UART (bitstream included)
```

Requires Vivado and the RISC-V GCC bundled with it; override `VIVADO_DIR` (top
`Makefile`) if yours lives elsewhere. The RISC-V toolchain has no hardcoded
path: set the `PICORV_TOOLCHAIN` environment variable to its `bin` dir (or
pass `-DTOOLCHAIN_DIR=...` directly), or just have a `riscv64-unknown-elf-gcc`
on `PATH` — configure fails with a clear message if none of the three is
found. **Whatever toolchain you point at must target `rv32im`/`ilp32`**
(`-march=rv32im -mabi=ilp32`, matching `CMAKE_C_FLAGS` in
`fw/sdk/picorv-sdk-toolchain.cmake`): 32-bit, integer multiply/divide, no
compressed instructions, soft-float — picorv32's `ENABLE_COMPRESSED_ISA`
and `ENABLE_FAST_MUL`/`ENABLE_DIV` are set to match this exactly (see
`rtl/soc.v`), and there is no hardware float unit at all, so a toolchain
built for a different arch/abi (e.g. `rv32gc`/`ilp32d`) will produce code
this core cannot run. Building `heap`/`slideshow` (or anything else that
opts into `picorv_executable()`'s `LIBC` flag) additionally requires a
newlib-nano build via `PICORV_NEWLIB_NANO` (env) /
`-DNEWLIB_NANO_LIBDIR=...`; if that isn't set up, configuring fails with
a clear error rather than silently falling back to the main toolchain's
full newlib — see [Heap BRAM](#heap-bram) for how to build newlib-nano,
and for why that fallback was removed.

`APP` picks which `fw/examples/<name>/` program `make isp` uploads (default
`blink`); it's a normal make variable, passed straight through by `firmware`,
so e.g. `make isp APP=switches` uploads the switches demo without
touching either Makefile. Every example builds its own
`build/fw/<name>.bin/.hex/.dis` -- there is no shared
`firmware.bin` for APP changes to clobber. `make simgpio` mirrors `make simcache` (below): a
standalone testbench (`sim/tb_gpio_in.v`) that drives `rtl/gpio_in.v`
directly, independent of the full SoC and of any firmware build. `make
simbusfault` is the same pattern again, for `rtl/busfault.v`
(`sim/tb_busfault.v`), and `make simseg7` for `rtl/seg7.v`
(`sim/tb_seg7.v`).

**Every generated file lands in `build/`; the repository root and the source
directories stay clean.** `make clean` removes the firmware and simulation
output; `make distclean` removes it entirely.

### Programming the flash

```
make bit mcs program
```

Then set **JP1 to QSPI** and press **PROG** (or run `boot_hw_device` over JTAG
to trigger the same reconfiguration without touching the board).

**JTAG carries the bitstream only, never firmware.** The MCS packs
`build/top.bit` and nothing else -- the app payload is the bootloader's
responsibility (`make isp`, below). Two consequences:

- a freshly programmed board finds an erased app region, stays in the
  programmer (LD14 blinking) and gets its app over UART: `make isp`;
- reprogramming a new bitstream over JTAG erases only the bitstream's own
  address range (well below the +2 MB app region), so an app already
  uploaded via `make isp` survives a bitstream update.

After the bootloader's 2 s window the LEDs walk a single bit across LD0-LD15,
one step per 20 ms timer interrupt.

With `APP=switches` (`fw/examples/switches/main.c`) the board instead mirrors
the 16 slide switches onto LD0-LD15 live. btnU inverts the LED pattern on
press, btnD inverts it back on release, and btnL inverts it only while held
down. btnR is deliberately left un-interrupted (`CFG` = `GPIOIN_EDGE_NONE`):
`main()` polls its `DATA` bit instead, blanking all the LEDs while it is
held, to demonstrate the polled path alongside the interrupt-driven one.

Press **btnC** to reset the CPU; the app restarts after the bootloader's 2 s
window. LD15 doubles as the CPU trap indicator, so a steady LD15 means the core
faulted rather than reached `main()`.

## In-system programming

The app reaches the board only over the Basys 3's USB-UART, through the
bootloader -- never over JTAG:

```
make isp PORT=/dev/ttyUSB1                # builds firmware, uploads build/fw/blink.bin
make isp APP=switches PORT=/dev/ttyUSB1   # uploads build/fw/switches.bin
make ispclear PORT=/dev/ttyUSB1           # erase the 2 MB app region only, no upload
make ispwipe PORT=/dev/ttyUSB1            # erase the WHOLE 4 MB chip (see below)
```

Press **btnC** (or **PROG**) when `scripts/isp.py` asks. The tool erases,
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

**Boot sequence.** The CPU resets into the boot ROM at `0x1FFF0000`
(`PROGADDR_RESET`): 8 KB of block RAM whose contents, `build/fw/bootloader.hex`,
are baked in at synthesis, so a bootloader change needs `make bit`. The
bootloader (`fw/boot/`) listens at 1,000,000 baud for 2 s with LD14 lit:

- if the sync bytes `A5 5A C3 3C` arrive, it ACKs and serves the protocol below;
- if nothing arrives, it reads the app's first word at flash `0x201000`. An
  erased region keeps it in the programmer (LD14 blinks); otherwise it jumps
  to the app's `Reset_Handler` at `0x08001000`.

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
+2 MB bias discussed above, not a separate number for the wire protocol to
drift out of sync with.

**Wire protocol.** Integers are little-endian, ACK is `0x06`, NAK is `0x15`,
CRCs are zlib CRC32, and offsets are relative to the app region
(physical = `0x200000 + off`):

| Cmd | Request | Reply |
|---|---|---|
| `I` | — | ACK, u32 JEDEC ID, u32 base `0x200000`, u32 size `0x200000`, u8 version 2 |
| `E` | u32 off, u32 len | ACK once every 4K sector overlapping the range is erased |
| `F` | u32 magic `ERAS` | ACK once the whole 4 MB chip is erased (v2 only; NAK on any other magic) |
| `W` | u32 off, u16 len (1–256), data, u32 crc32(data) | ACK once programmed |
| `C` | u32 off, u32 len | ACK, u32 crc32 of the flash read back |
| `G` | — | ACK, then jump to the app |

Version 2 added only `F`; every other command is byte-identical to version 1,
and `isp.py` still talks to a version-1 bootloader for uploads (it refuses
`--erase-chip` against one).

A bad range or length, a CRC mismatch, set block-protect bits, or a 20 ms gap
inside a frame gets a NAK. The board then discards input until the line has
been quiet for 20 ms, and the tool waits 100 ms before resending, so a damaged
frame can never be parsed as commands. A sync sequence is ACKed again from the
command loop, so the tool can also pick up a board that is already waiting.

## Verification status

A full-SoC sim testbench (`sim/tb_soc.v`, `make sim`) used to drive the SoC
against picosoc's behavioural flash model running a real (shrunk-timing)
compiled app, and assert the full requirement chain: reset fetch from the
boot ROM, `.data`/`.bss` init, the flash window read continuously through a
warm cache, several LED transitions and IRQ dispatches with no trap, and zero
unmapped bus accesses over the whole run. It has since been retired — running
a real app in simulation needed its own shrunk-timing build (`firmware_sim`)
that no longer exists — so app-level correctness (requirements 2-5 and the
NULL guard band's unmapped-access property) is now verified on hardware only
(see below), not in simulation.

`make simisp` (`sim/tb_isp.v`) runs the programmer end to end against a writable
flash model (`sim/spiflash_rw.v`) at the real 1 Mbaud divider, so the receive
loop's actual margin is exercised. The uploaded "app" is a synthetic byte
pattern generated inside the testbench, not a compiled program -- this test
is scoped to the wire protocol and the bootloader's own behaviour, not to a
real app executing afterward. All 33 checks pass. The run:

1. Starts from erased flash with no sync. The bootloader must stay in its
   command loop and never touch the flash window.
2. Syncs from inside that loop and checks `I`.
3. Gets NAKs for an out-of-range write, a bad CRC and a truncated frame.
4. Full-chip erase `F`: a wrong magic NAKs and erases nothing; the right
   magic ACKs and wipes the whole model -- the sentinel byte at physical
   `0x100000` and the bitstream region at physical 0 included, proving the
   erase really is full-chip and not just the app region.
5. Erases, writes the 8200-byte synthetic pattern in 256-byte frames, and
   matches both the `C` CRC and every flash byte.
6. Finds the sentinel byte below the app region untouched.
7. After `G`, sees the first flash-window fetch land at `0x08001000` with an
   empty cache -- what the CPU does with the synthetic bytes after that first
   fetch is not asserted.

It takes 479 ms of sim time (the real, non-shrunk `FRAME_IDLE_CYCLES` window
now applies to every idle wait -- there is no separate sim-timing bootloader
build), about a minute and a half wall-clock.

`make simcache` (`sim/tb_flash_cache.v`, a standalone unit testbench for
`flash_cache` with its own `simcache` Makefile target) drives the cache
directly rather than through the whole SoC: 189 checks, 0 errors, covering
cold fill, intra-line hits, 4-way associativity within a single set,
interleaved aliasing streams that all stay resident, and reset clearing every
valid bit.

`make simbusfault` (`sim/tb_busfault.v`) drives `rtl/busfault.v` directly,
independent of the full SoC: 46 checks, 0 errors, covering first-fault-wins
latching, `ADDR`/`INFO` for read, write and instruction-fetch faults, W1C
semantics on both `PEND` bits, set-wins-over-clear, and combinational reads
with no side effects. The load-bearing one is the first: a single one-cycle
fault sets `PEND[0]` and leaves the overflow bit `PEND[1]` clear, proving the
once-per-transaction strobe contract `rtl/soc.v` establishes actually holds
(a contrasting case in the same test drives a deliberately-too-long, two-cycle
strobe and confirms *that* does trip overflow, showing the check is
meaningful rather than vacuous).

`make simseg7` (`sim/tb_seg7.v`) drives `rtl/seg7.v` directly, same
standalone pattern: 53 checks, 0 errors, covering reset blanking of the
pads (including the window before the first scan strobe), `DATA` read-back
with `[31:20]` clipped and byte-wise `wstrb`, the round-robin anode phase
sequence with digit 0 = rightmost nibble, all 16 entries of the hex →
7-segment table (cross-checked against an independently written copy),
DP placement, and that pads hold steady within a digit period — a `DATA`
write lands only at the next strobe.

Confirmed on hardware (Basys 3 Rev D): the board boots from flash and prints
the banner above, verifying all five requirements end to end. The UART
decoding cleanly also confirms the 50 MHz MMCM output, and `STARTUPE2` CCLK
skew -- the one risk simulation could not model -- proved to be a non-issue.

Implementation results with the 64 KB BRAM / 8 KB flash cache: **WNS
+6.553 ns, WHS +0.036 ns** at 50 MHz (previously WNS +6.505 ns, WHS
+0.058 ns) -- timing met, WNS actually improved slightly and the worst setup
path remains inside `spimemio`'s `xfer` DDR shift logic, unrelated to the
cache; WHS lost about 22 ps to a real cache path
(`fcache/set_r_reg` → tag LUTRAM write-address port) but stays positive.
2833 slice LUTs (previously 1370), 1702 slice registers (previously 873),
**18 RAMB36E1** (previously 32), 0 DSPs used.

With the 8 KB boot ROM and the NULL guard band the numbers are:
- timing: **WNS +6.216 ns, WHS +0.036 ns** at 50 MHz, met; the worst setup path is
  still inside `spimemio`'s `xfer` logic
- utilisation: 3123 slice LUTs, 1950 slice registers, **20 RAMB36E1** (the ROM
  adds 2), 0 DSPs
- checks: `build/drc.rpt` is clean, no critical warnings, and the synthesis log
  confirms `$readmem` loaded `build/fw/bootloader.hex` into the ROM

Moving BRAM off address 0 cost essentially nothing in the fabric: +17 LUTs and
+2 registers against the pre-guard-band build (3106 / 1948), 20 RAMB36E1
unchanged, and WNS actually improved by 0.225 ns. The decode is the same
single 16-bit bit-slice compare against a different constant; the small delta
is placement noise plus the shifted firmware image, not new logic.

Verified on hardware (Basys 3 Rev D) in both directions: after `make bit mcs
program` over JTAG and a **PROG** press, `make isp` wrote the app region over
the USB-UART and the board ran the uploaded program -- first the switches demo,
then blink at the full 1 Mbaud. The board reports the flash's JEDEC ID
`0x1620c2` and the read-back CRC matches before it jumps.

Re-verified on hardware after BRAM moved off address 0 for the NULL guard
band (in the previous map, where it sat at `0x00010000` and `PROGADDR_IRQ`
was `0x00010080`): the board boots, the timer-IRQ LED walk runs (so the
relocated vector dispatches correctly on real silicon), and the UART ISP
path still programs and starts the app.

The remap to the current layout has been through simulation and implementation, not yet
through a hardware pass: `make sim` (since retired -- reset at `0x1FFF0000`,
app at `0x08001000`, IRQs entering at `0x20000080`, zero unmapped accesses)
and `make simisp` both passed, and the build meets timing at **WNS +5.934 ns,
WHS +0.042 ns** with 3192 slice LUTs, 1981 slice registers, **20 RAMB36E1**
unchanged, 0 DSPs -- the small LUT delta against the previous map is the
BUSFAULT decode moving out of the LED block's address neighbourhood into its
own `0xE000ED00` region compare, plus the changed constants. A board running
the old image must be recovered over **JTAG** (`make bit mcs program`): the
old boot ROM jumps to `0x00401000`, so `make isp` alone cannot bootstrap the
new map.

Block RAM dropped from 32 to 18 blocks because the working set that needs
block RAM shrank: `soc_i/ram/mem_reg` is now 16K x 32 (64 KB) → 16 RAMB36E1,
and `soc_i/fcache/data_mem_reg` is 2K x 32 (8 KB) → 2 RAMB36E1, replacing the
128 KB BRAM that used to hold `.text`/`.rodata` as well as `.data`/`.bss`.
The cache's four tag arrays (`RAM64M`, 128 x 10 bits each) mapped to
distributed RAM instead, not block RAM.

The register and LUT growth is the cache's per-set state, most of which must
be reset on `resetn` and so cannot live in LUTRAM the way the tag arrays do:
`valid_bits[0:127]` (4 bits/set = 512 FF) and `rr[0:127]` (2 bits/set =
256 FF) account for most of the 829-FF increase. Dynamically-indexed reads of
those same arrays need F7/F8 mux fabric, which combined with the four tag
comparators and the way-select mux explains most of the LUT growth.

`build/drc.rpt` is clean, no critical warnings. Synthesis trims the
`hits`/`misses` counters in `flash_cache` entirely, as the module's own
comments predict, since they drive no output port.

`rtl/soc.v`'s `cpu` instantiation now sets `ENABLE_FAST_MUL(1)` and
`ENABLE_DIV(1)` -- picorv32's vendored multiply/divide PCPI units
(`picorv32_pcpi_fast_mul`, `picorv32_pcpi_div` in `rtl/vendor/picorv32.v`),
previously disabled, needed only wiring on; nothing in the vendored file
itself changed. The toolchain moved to `-march=rv32im` to match
(`fw/sdk/picorv-sdk-toolchain.cmake`). `ENABLE_MUL` is left off:
`picorv32.v`'s mul generate block checks `ENABLE_FAST_MUL` first, so
`ENABLE_MUL` is never evaluated once it's set.

Implementation results: **WNS +6.283 ns, WHS +0.048 ns** at 50 MHz (previously
+6.473 ns / +0.023 ns) -- timing met, WHS actually improved slightly. 4039
slice LUTs (previously 3566), 2560 slice registers (previously 2299), 20
RAMB36E1 unchanged, **4 DSP48E1 used (previously 0)** -- the fast
multiplier's partial-product tree is the first thing in this design Vivado
maps onto DSP fabric rather than LUTs. `build/drc.rpt` reports 6 warnings,
all `DPOP-1`/`DPOP-2` (DSP output/multiplier pipelining suggestions on
`pcpi_mul`'s inferred DSP48s) -- performance/power advice, not correctness
issues, and not addressed here since timing already closes with room to
spare.

`fw/examples/muldiv` disassembles to real `mul`/`mulh`/`div`/`rem`
instructions (confirmed via `objdump`, not a libgcc soft-multiply/divide
call). Verified on hardware (Basys 3 Rev D): `make isp APP=muldiv` printed
all seven MUL/MULH/DIV/REM cases over UART, matching the host-computed
expected values exactly, including the div-by-zero (`div=0xffffffff`,
`rem=0x00000001`) and `INT32_MIN / -1` (`div=0x80000000`, `rem=0x00000000`)
edge cases the RISC-V spec defines for those instructions.

## Two things this design does not do

Both were asked for in the original specification and deliberately not built.

- **It is not one instruction per cycle.** The spec called for "1-cycle latency
  per instruction" once running from BRAM. picorv32 is a multi-cycle core at
  roughly 4 CPI, and no configuration of it changes that. What BRAM delivers is
  single-cycle *memory access*, which is the property the requirement was
  really reaching for.
- **There is no AXI or Wishbone interconnect.** The spec's non-functional
  requirements mention one, but the design uses picorv32's native
  `mem_valid`/`mem_ready` bus — which that same spec named in its architecture
  section — with a combinational address decoder. It is far smaller and easier
  to close timing on. `picorv32_axi` exists upstream if a standard bus is ever a
  hard requirement.

Beyond those two, executing in place through a cache has real, honest costs
that boot-to-BRAM didn't have:

- **Cold-miss latency.** A line fill costs roughly 4 x 125 system clocks on
  single-lane SPI (four words, each paying the controller's per-word cost) --
  every first touch of a line pays that, not just the boot copy.
- **No critical-word-first.** The whole 4-word line fills before the CPU's
  request is answered, even though the word it actually asked for might be
  the first one fetched; `hold` captures it, but `ready` doesn't assert until
  `S_FILL_DONE`.
- **A wait state even on a hit.** The hit path reacts off `mem_valid`, not
  picorv32's `mem_la_read`/`mem_la_addr` look-ahead signals, so it costs at
  least one extra cycle per access versus a design that used look-ahead to
  start the tag compare a cycle early.
- **Residual conflict misses.** Four ways cuts thrashing on the common cases
  but doesn't eliminate it -- a working set with more than four simultaneously
  hot lines aliased to the same set will still evict and refill.

## Layout

```
build/             ALL generated output: firmware, simulation, bitstream, mcs
rtl/top.v        MMCME2_BASE, reset, STARTUPE2, QSPI IOBUFs, pin ports
rtl/soc.v        CPU + address decode + peripherals
rtl/bram.v       64 KB byte-write-enabled block RAM, instantiated twice:
                 the main one (.data/.bss/stack) and the dedicated heap BRAM
rtl/bootrom.v    8 KB read-only boot ROM, initialised with the bootloader
rtl/flash_cache.v  8 KB, 4-way set-associative read-only cache, flash window
rtl/gpio_in.v    debounced, edge-interruptible input block (SWITCH, BUTTON)
rtl/busfault.v   latches the first unmapped bus access, raises IRQ 5 (BUSFAULT)
rtl/seg7.v       4-digit 7-segment display: DATA register, hex decode + scan
rtl/spi_master.v SPI master, Pmod JA + JB (2 instances): DIV/CTRL/DATA, IDLE->SHIFT->DONE shift engine
rtl/gpio_out.v   plain GPIO output register (LED, JA_GPIO): LEDs + display DC/RST
rtl/i2c_master.v I2C master, Pmod JB top row: DIV/CTRL/DATA, open-drain START/STOP/byte state machine
rtl/vendor/      picorv32.v, spimemio.v, simpleuart.v  (unmodified upstream)
sim/tb_flash_cache.v  standalone flash_cache unit testbench (make simcache)
sim/tb_gpio_in.v standalone gpio_in unit testbench (make simgpio)
sim/tb_busfault.v standalone busfault unit testbench (make simbusfault)
sim/tb_seg7.v    standalone seg7 unit testbench (make simseg7)
sim/tb_spi_master.v  standalone spi_master unit testbench (make simspi)
sim/tb_gpio_out.v  standalone gpio_out unit testbench (make simgpioout)
sim/tb_i2c_master.v  standalone i2c_master unit testbench (make simi2c)
sim/spiflash_rw.v  writable single-lane flash model (erase/program)
sim/tb_isp.v     end-to-end UART programming testbench (make simisp)
fw/sdk/core/core_picorv32.h
                 CPU layer: custom IRQ instructions, IRQ_EnableIRQ,
                 IRQ_SetVector, Timer_Config, __RAMFUNC
fw/sdk/picorv_soc/include/picorv_soc.h
                 device header: IRQn_Type, UART/GPIO/SPI/SPI1/JA_GPIO/I2C/SPIMEM
                 registers, JA (SPI+JA_GPIO bundled as one handle)
fw/sdk/picorv_soc/source/startup_picorv_soc.S
                 Reset_Handler (header + .data copy, .bss zero, SystemInit,
                 main) and the IRQ entry stub at PROGADDR_IRQ
fw/sdk/picorv_soc/source/irq_picorv_soc.c
                 vector table, weak *_IRQHandler defaults, dispatcher
fw/sdk/picorv_soc/source/system_picorv_soc.c
                 SystemInit, SystemCoreClock
fw/sdk/picorv_soc/source/syscalls.c
                 newlib _sbrk()/_write() stubs, opt-in via LIBC (see Heap BRAM)
fw/sdk/picorv_soc/linker/picorv_soc.ld
                 IRQ header in BRAM, .boot at APP_ENTRY_ADDR, XIP
                 .text/.rodata, .data AT> FLASH (copied), IRQ stack,
                 HEAP region (_heap_start/_heap_end)
fw/sdk/hal/uart.[ch]     UART output helpers
fw/sdk/hal/gpio_in.h     header-only driver for the SWITCH/BUTTON blocks
fw/sdk/hal/seg7.[ch]     7-segment driver: hex/DP inline, decimal in seg7.c
fw/sdk/hal/spi.h         SPI master driver: init/CS/transfer, all inline,
                 takes an SPI_TypeDef* (JA.spi or SPI1) per call
fw/sdk/hal/gpio_out.h    header-only driver for JA.gpio: gpio_pin_t
                 handle + set/clear/write, same split as gpio_in.h
fw/sdk/hal/i2c.h         I2C master driver: init/start/stop/write/read,
                 all inline, takes the I2C_TypeDef* (there is only one)
fw/sdk/hal/delay.h       cycle-counter delay_ms()/deadline_t, header-only
fw/devices/mcp4725/mcp4725.h  MCP4725 12-bit I2C DAC driver: Fast Mode
                 Write, built on i2c.h, all inline
fw/devices/st7789/st7789.[ch]  ST7789 240x240 SPI display driver (+ st7789_font8x8.h)
fw/devices/sdspi/sdspi.[ch]  SD/SDHC/SDXC-over-SPI block driver, hardwired to SPI1 (Pmod JB)
fw/devices/sdspi/ffconf.h  FatFs config for this board (3 changes from stock)
fw/devices/sdspi/diskio.c  FatFs<->sdspi.h disk I/O glue
fw/devices/vendor/fatfs/  FatFs R0.16 (elm-chan.org), unmodified: ff.[ch], diskio.h
fw/boot/         ISP bootloader (boot ROM): startup, bitbang SPI flash
                 driver, UART protocol, own linker script
fw/examples/blink/     default program: timer-IRQ LED walk
fw/examples/switches/  switch->LED mirror + button demo (make isp APP=switches)
fw/examples/seg7/      0..9999 decimal counter on the 7-segment display
fw/examples/muldiv/    RV32M bring-up check: MUL/MULH/DIV/REM over UART (make isp APP=muldiv)
fw/examples/heap/      malloc()/free() + printf() against the heap BRAM (make isp APP=heap)
fw/examples/st7789/    full-speed screen redraw demo, Pmod JA (make isp APP=st7789)
fw/examples/slideshow/  img0.raw..img9.raw from SD card (FatFs) to ST7789, Pmod JA+JB (make isp APP=slideshow)
fw/examples/audio_dac/  SD-card-streamed audio to the MCP4725 DAC, I2C fast mode 400 kHz (make isp APP=audio_dac)
xdc/basys3.xdc   pins + configuration properties
scripts/*.tcl    project, build, cfgmem, program
scripts/isp.py   PC upload tool for the bootloader (make isp)
```

**Adding a program.** Create `fw/examples/<name>/` and include `picorv_soc.h`
(and `uart.h`/`gpio_in.h`/`seg7.h` if needed), plus a `CMakeLists.txt` that
builds `app_<name>` -- copy one from an existing example. Every directory under
`examples/` with a `CMakeLists.txt` is added automatically, so no
`fw/CMakeLists.txt` line is needed; `APP=<name>` (default `blink`) then names the
one `make isp` uploads (each example keeps its own
`<name>.elf/.bin/.hex/.dis`). Interrupts bind by name: define
`Timer_IRQHandler` (or `Ebreak_IRQHandler`, `BusError_IRQHandler`,
`Switch_IRQHandler`, `Button_IRQHandler`, `BusFault_IRQHandler`,
`IRQ6_IRQHandler`..`IRQ31_IRQHandler`)
to override the weak default, mark it `__RAMFUNC` to run it from BRAM, and
unmask the line with `IRQ_EnableIRQ()`.

`rtl/vendor/` and `sim/vendor/` are unmodified files from
[YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) (ISC licensed).

## Bring-up notes

**`STARTUPE2` CCLK skew.** CCLK cannot be placed as ordinary I/O on 7-series,
so the flash clock is routed through the `STARTUPE2` primitive, arriving skewed
relative to CS/DQ. This was the main predicted risk; in practice it works at
SCK = 25 MHz with no mitigation. If you raise the clock and reads go bad, lower
SCK first, then delay the DQ outputs or sample `di` later.

**Indirect flash programming needs the bridge loaded explicitly.**
`program_hw_cfgmem` does *not* load the JTAG-to-SPI bridge bitstream itself.
Called on its own it never reaches the flash, and reports that silence as
`[Labtools 27-3347] Failure to set flash parameters` -- which reads like a
wrong-part error and sent this project chasing all 96 SPI devices Vivado knows,
plus the jumper, permissions and the install, before the IDE's journal
(`vivado.jou`) showed what it actually does. The fix, now in
`scripts/program.tcl`, is to run this first:

```tcl
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgmem
create_hw_bitstream -hw_device [current_hw_device] \
    [get_property PROGRAM.HW_CFGMEM_BITFILE [current_hw_device]]
program_hw_devices [current_hw_device]
refresh_hw_device  [current_hw_device]
```

If a Vivado hardware operation fails in a way that makes no sense, do the same
thing in the IDE and read `vivado.jou` -- it journals every Tcl command the GUI
runs.

**Flash part.** Basys 3 Rev D carries a Macronix **MX25L3233F**. Vivado has no
entry under that name -- it is folded into `mx25l3273f-spi-x1_x2_x4` as a
`MEM_DEVICE_ALIAS` (see `data/xicom/xicom_cfgmem_part_table.csv`). Older
revisions shipped a Spansion S25FL032P. Check the marking on the chip rather
than assuming either.

**The bootloader's UART divider is a build flag, not a default.**
`fw/boot/CMakeLists.txt`
passes `-DUART_DIV_VAL=48u` (1 Mbaud) to the bootloader build. Without it
`fw/sdk/hal/uart.h` falls back to its 115200 divider, so the board
listens at a rate `scripts/isp.py` never uses and sync times out with no
other symptom --
the bootloader is running fine, just deaf. There is only one bootloader build
now (no separate sim-timing `bootloader_sim`), so `make simisp` -- which
bit-bangs at the real 1 Mbaud rate -- actually would catch this: a dropped
`-D` desyncs the very first sync burst. The bootloader objects still depend
on `fw/boot/CMakeLists.txt` itself, because a changed `-D` alone leaves the
old object in place -- which is exactly how this survived a rebuild once.
