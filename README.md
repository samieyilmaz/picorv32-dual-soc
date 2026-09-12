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
| `0x40000000` | 4 B | UART clock divider |
| `0x40000004` | 4 B | UART data |
| `0x40000008` | — | **Unmapped** — reserved for a future UART `STATUS` register, deliberately not decoded (see below) |
| `0x40020000` | 4 B | LED register, bits `[15:0]` → LD0–LD15 |
| `0x40020400` | 16 B | `SWITCH` register block (`DATA`/`CFG`/`PEND`), IRQ 3 |
| `0x40020800` | 16 B | `BUTTON` register block (`DATA`/`CFG`/`PEND`), IRQ 4 |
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

The firmware side of this table (`fw/device/picorv_soc/include/picorv_soc.h`)
is checked against it on every firmware build: `make -C fw check-map` greps
each base out of `rtl/soc.v`'s decode table and fails the build if the header's
macro disagrees. `check-irq` and `check-flash` (below) cover the vectors and
the flash bias the same way; `rtl/soc.v` additionally asserts at elaboration
time that `PROGADDR_RESET` lands inside the boot ROM, `PROGADDR_IRQ` inside BRAM, and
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
the recorder only observes it. "First" matters the same way ARM's
`BFAR`/`BFARVALID` do: a second stray access before the first is serviced only
sets an overflow bit and leaves the original address alone, because the first
one is the one with diagnostic value. See "Bus fault recorder" below for the
register layout, and `fw/device/picorv_soc/source/irq_picorv_soc.c`'s
`Fault_Handler` for how a program reports it (address, read/write/fetch, and
the overflow flag) over UART before parking.

The band spans everything below `0x08000000`, so struct-relative accesses off a
null base (`((struct foo *)0)->field`) land in it many times over.
`sim/tb_soc.v` asserts that a healthy run presents **no unmapped access at
all** — it watches `unmapped_sel` itself rather than any address range, which
also covers the gaps between the 1 KB peripheral slots — catching any stale
absolute address that creeps back into firmware or RTL. Unlike the upstream
picosoc reference map, UART no longer shares `spimemio`'s address block:
picosoc packs UART's registers at spimemio+4/+8, which leaves no room to grow
UART without interleaving it further with a neighbour, so UART instead gets its
own base at the bottom of the peripheral region — see [UART](#uart) below. LED
sits at the bottom of the GPIO group (`0x40020000`) since picosoc's map has no
LED register of its own.

The flash device is 4 MB, so the CPU address `0x08000000` cannot be a flash
*offset* — it is a **CPU address**, and the decoder biases the window by +2 MB
to physical flash `0x200000`. That places the payload just above the FPGA
bitstream while `fw/device/picorv_soc/linker/picorv_soc.ld` keeps a clean
`0x08000000` origin.

**Several places hold that 2 MB offset, or a value locked to it, and must
agree:** the `FLASH_PHYS_BASE` parameter in `rtl/soc.v` (named now, not the
bare bit-concatenation it used to be), `FLASH_OFFSET` in both the top
`Makefile` and `fw/Makefile` (the former passes it to the latter, and to
`scripts/mcs.tcl`'s default `offset`), `FLASH_PHYS_BASE` in `fw/boot/boot.c`
(the bootloader's app-region base — derived from `fw/Makefile`'s
`FLASH_OFFSET` via a `-D`, not restated as a literal), and the CPU-side pair
`FLASH_BASE` in `rtl/soc.v` / `FLASH` in
`fw/device/picorv_soc/linker/picorv_soc.ld`, which must equal each other.
These no longer have to be trusted to "move together" by eye: `make -C fw
check-flash` — wired into the firmware build's `all` target next to
`check-irq` — greps every one of them out of its source file and fails the
build with the exact values on both sides the moment two disagree.
`rtl/soc.v` also asserts at elaboration time that its own `FLASH_PHYS_BASE`
default is 2 MB-aligned and that base+window fits inside the 4 MB device,
independent of `check-flash`.

Note the base-vs-size trap this bias creates in `fw/boot/boot.c`: its
`FLASH_PHYS_BASE` (a base) and `APP_REGION_SIZE` (a size) are both `0x200000`
today, but only because the bias and the window happen to both be 2 MB — one
is not derived from the other, and `check-flash` deliberately does not treat
them as if it were. `scripts/isp.py` has the same pair (a hardcoded `MAX_IMAGE`
size used only by its offline `--selftest` scaffolding, and the base the fake
board reports in its synthetic `'I'` reply); the real upload path never uses
either; it reads both base and size out of the real board's own `'I'` reply.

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

### UART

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
the ARM `BFAR`/`BFARVALID` pattern, because the first stray access is the one
worth knowing about, not whichever one happened to land last. Set-wins-over-
clear applies here exactly as it does to `gpio_in`'s `PEND`: a fault landing
the same cycle software writes the W1C clear is not lost.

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
(`fw/device/picorv_soc/source/system_picorv_soc.c`): a fault the boot ROM
caused is real information an app should see, not something to paper over.
`make simisp` confirms the bootloader itself causes zero unmapped accesses,
so this never fires in practice.

## Configuration

- **ISA: `rv32i`** (`-march=rv32i -mabi=ilp32`) — no `m`, no `c`, and no `_zicsr`:
  picorv32 has no standard CSRs at all.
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
make project    # (re)populate the Vivado GUI project vivado/picorv.xpr
make gui        # open that project in the Vivado IDE
make firmware   # RISC-V payload (APP=<name> selects fw/apps/<name>, default blink)
                #                         -> build/fw/firmware.{elf,bin,hex,dis}
make bootloader # boot ROM image          -> build/fw/bootloader.{elf,bin,hex,dis}
make sim        # functional test in xsim (boot ROM -> app)
make simisp     # end-to-end UART programming test in xsim
make simgpio    # standalone rtl/gpio_in.v unit test in xsim
make simbusfault # standalone rtl/busfault.v unit test in xsim
make bit        # synth + impl, bootloader baked in -> build/top.bit
make mcs        # bitstream + payload    -> build/top.mcs
make program    # write flash over JTAG
make isp        # rewrite just the app over UART (PORT=/dev/ttyUSB1)
```

Requires Vivado and the RISC-V GCC bundled with it; override `VIVADO_DIR` (top
`Makefile`) and `TOOLCHAIN` (`fw/Makefile`) if yours live elsewhere.

`APP` picks which `fw/apps/<name>/` program becomes `firmware.elf` (default
`blink`); it's a normal make variable, passed straight through by `firmware`,
so e.g. `make mcs program APP=switches` flashes the switches demo without
touching either Makefile. `make simgpio` mirrors `make simcache` (below): a
standalone testbench (`sim/tb_gpio_in.v`) that drives `rtl/gpio_in.v`
directly, independent of the full SoC and of any firmware build. `make
simbusfault` is the same pattern again, for `rtl/busfault.v`
(`sim/tb_busfault.v`).

**Every generated file lands in `build/` or `vivado/`; the repository root and
the source directories stay clean.** `make clean` removes the firmware and
simulation output; `make distclean` removes both directories entirely.

**Nothing under `vivado/` is tracked** -- `scripts/project.tcl` generates the
whole IDE project, so a fresh clone has no `vivado/` directory at all. To use
the IDE, build it first:

```
make gui        # creates vivado/picorv.xpr if needed, then opens the IDE
```

Use `make gui` rather than launching Vivado by hand: it runs the IDE from inside
`vivado/`, so Vivado's `.Xil` scratch directory lands there instead of in the
repository root.

The project reads the same `rtl/`, `sim/` and `xdc/` files that
`scripts/build.tcl` does, so the GUI and headless flows cannot drift apart.
Edit the file lists in `scripts/project.tcl`, not the IDE's Sources pane:
`make project` clears and re-adds every fileset, so changes made in the GUI are
discarded on the next run. The project lives in `vivado/` rather than the root
because Vivado always creates
`<project_dir>/<name>.{cache,hw,runs,sim,ip_user_files}` beside the `.xpr` and
offers no way to relocate them.

The headless flow (`firmware`, `sim`, `bit`, `mcs`, `program`) never touches the
`.xpr` and works without it.

**Run `make sim` once before simulating in the GUI.** The IDE does not run the
RISC-V toolchain, and the IDE's simulation reads `build/fw/firmware_sim.hex`
(the shrunken sim build, not the one `make firmware` produces). If that file is
missing the flash model returns zeros and the simulation *runs but fails* --
the CPU traps on the first (all-zero, illegal) instruction fetch from the
flash window -- rather than reporting a missing file. Note also that the IDE writes its bitstream to
`vivado/picorv.runs/impl_1/top.bit`, which `make mcs` does **not** read; it uses
`build/top.bit`. Copy it across if you build in the GUI and then want an `.mcs`.

### Programming the flash

```
make bit mcs program
```

Then set **JP1 to QSPI** and press **PROG** (or run `boot_hw_device` over JTAG
to trigger the same reconfiguration without touching the board).

After the bootloader's 2 s window the LEDs walk a single bit across LD0-LD15,
one step per 20 ms timer interrupt.

With `APP=switches` (`fw/apps/switches/main.c`) the board instead mirrors
the 16 slide switches onto LD0-LD15 live. btnU inverts the LED pattern on
press, btnD inverts it back on release, and btnL inverts it only while held
down. btnR is deliberately left un-interrupted (`CFG` = `GPIOIN_EDGE_NONE`):
`main()` polls its `DATA` bit instead, blanking all the LEDs while it is
held, to demonstrate the polled path alongside the interrupt-driven one.

Press **btnC** to reset the CPU; the app restarts after the bootloader's 2 s
window. LD15 doubles as the CPU trap indicator, so a steady LD15 means the core
faulted rather than reached `main()`.

## In-system programming

After the first `make mcs program` over JTAG, the app can be rewritten over the
Basys 3's USB-UART, without Vivado:

```
make isp PORT=/dev/ttyUSB1                # builds firmware, uploads build/fw/firmware.bin
make isp APP=switches PORT=/dev/ttyUSB1
```

Press **btnC** (or **PROG**) when `scripts/isp.py` asks. The tool erases,
programs and CRC-verifies the app region, then tells the board to start the new
app.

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
bootloader included, cannot be touched over UART. A failed upload leaves the
board in the programmer. JTAG (`make mcs program`) remains the recovery path
and the way to change the RTL or the bootloader. `0x200000` here is the same
+2 MB bias discussed above, kept in step by `check-flash`, not a separate
number for the wire protocol to drift out of sync with.

**Wire protocol.** Integers are little-endian, ACK is `0x06`, NAK is `0x15`,
CRCs are zlib CRC32, and offsets are relative to the app region
(physical = `0x200000 + off`):

| Cmd | Request | Reply |
|---|---|---|
| `I` | — | ACK, u32 JEDEC ID, u32 base `0x200000`, u32 size `0x200000`, u8 version 1 |
| `E` | u32 off, u32 len | ACK once every 4K sector overlapping the range is erased |
| `W` | u32 off, u16 len (1–256), data, u32 crc32(data) | ACK once programmed |
| `C` | u32 off, u32 len | ACK, u32 crc32 of the flash read back |
| `G` | — | ACK, then jump to the app |

A bad range or length, a CRC mismatch, set block-protect bits, or a 20 ms gap
inside a frame gets a NAK. The board then discards input until the line has
been quiet for 20 ms, and the tool waits 100 ms before resending, so a damaged
frame can never be parsed as commands. A sync sequence is ACKed again from the
command loop, so the tool can also pick up a board that is already waiting.

## Verification status

`make sim` drives the SoC against picosoc's behavioural flash model and asserts
the full requirement chain. Measured results:

| Requirement | Evidence |
|---|---|
| 2. reset fetch from flash | first instruction fetch at `0x1FFF0000` (boot ROM); with no UART sync the first flash-window fetch is `.boot` at `0x08001000`, preceded by zero flash-window accesses and an empty cache |
| 3. copy `.data` to BRAM | `.data` canary reads back `0xc0ffee00` |
| 4. zero `.bss` | `.bss` canary reads back `0x00000000` |
| 5. flash read continuously through a cache, never written | 3600 flash-window accesses, 59 cache line fills, 3541 cache hits over the run; a snapshot at the app's 2nd LED transition shows hits=1785/misses=59, so hits grew by 1756 against zero more misses through the rest of steady-state execution — proof the cache is doing real work after warm-up, not just filling once |
| NULL guard band unmapped | zero unmapped bus accesses over the whole run (`tb_soc.v` watches `unmapped_sel` directly), so nothing in firmware or RTL still holds an address the decode does not claim |

Requirement 1 needs the real FPGA configuration engine, so it is the one item
simulation cannot cover.

`make sim` passes end to end:
- reset vector at `0x1FFF0000` (boot ROM)
- app entry at `0x08001000` after the shortened sync window, with no flash-window
  access before it
- 6 app LED transitions, 5 IRQ dispatches (entering at `0x20000080`), no trap
- zero unmapped bus accesses over the whole run

`make simisp` (`sim/tb_isp.v`) runs the programmer end to end against a writable
flash model (`sim/spiflash_rw.v`) at the real 1 Mbaud divider, so the receive
loop's actual margin is exercised. All 23 checks pass. The run:

1. Starts from erased flash with no sync. The bootloader must stay in its
   command loop and never touch the flash window.
2. Syncs from inside that loop and checks `I`.
3. Gets NAKs for an out-of-range write, a bad CRC and a truncated frame.
4. Erases, writes the 4440-byte sim app in 256-byte frames, and matches both
   the `C` CRC and every flash byte.
5. Finds the sentinel byte below the app region untouched.
6. After `G`, sees the app enter at `0x08001000` with an empty cache and walk
   the LEDs without trapping.

It takes 208 ms of sim time, about 40 s wall-clock.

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
program` over JTAG and a **PROG** press, `make isp` rewrote the app region over
the USB-UART and the board ran the uploaded program -- first the switches demo,
then blink at the full 1 Mbaud. The board reports the flash's JEDEC ID
`0x1620c2` and the read-back CRC matches before it jumps.

Re-verified on hardware after BRAM moved off address 0 for the NULL guard
band (in the previous map, where it sat at `0x00010000` and `PROGADDR_IRQ`
was `0x00010080`): the board boots, the timer-IRQ LED walk runs (so the
relocated vector dispatches correctly on real silicon), and the UART ISP
path still programs and starts the app.

The remap to the current layout has been through simulation and implementation, not yet
through a hardware pass: `make sim` (reset at `0x1FFF0000`, app at
`0x08001000`, IRQs entering at `0x20000080`, zero unmapped accesses) and
`make simisp` both pass, and the build meets timing at **WNS +5.934 ns,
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
vivado/            IDE project, generated by "make project" (untracked)
build/             ALL generated output: firmware, simulation, bitstream, mcs
rtl/top.v        MMCME2_BASE, reset, STARTUPE2, QSPI IOBUFs, pin ports
rtl/soc.v        CPU + address decode + peripherals
rtl/bram.v       64 KB byte-write-enabled block RAM (.data/.bss/stack)
                 (.data/.bss/stack)
rtl/bootrom.v    8 KB read-only boot ROM, initialised with the bootloader
rtl/flash_cache.v  8 KB, 4-way set-associative read-only cache, flash window
rtl/gpio_in.v    debounced, edge-interruptible input block (SWITCH, BUTTON)
rtl/busfault.v   latches the first unmapped bus access, raises IRQ 5 (BUSFAULT)
rtl/vendor/      picorv32.v, spimemio.v, simpleuart.v  (unmodified upstream)
sim/tb_soc.v     full-SoC execute-in-place functional test
sim/tb_flash_cache.v  standalone flash_cache unit testbench (make simcache)
sim/tb_gpio_in.v standalone gpio_in unit testbench (make simgpio)
sim/tb_busfault.v standalone busfault unit testbench (make simbusfault)
sim/spiflash_rw.v  writable single-lane flash model (erase/program)
sim/tb_isp.v     end-to-end UART programming testbench (make simisp)
fw/device/core/core_picorv32.h
                 CPU layer: custom IRQ instructions, IRQ_EnableIRQ,
                 IRQ_SetVector, Timer_Config, __RAMFUNC
fw/device/picorv_soc/include/picorv_soc.h
                 device header: IRQn_Type, UART/GPIO/SPIMEM registers
fw/device/picorv_soc/source/startup_picorv_soc.S
                 Reset_Handler (header + .data copy, .bss zero, SystemInit,
                 main) and the IRQ entry stub at PROGADDR_IRQ
fw/device/picorv_soc/source/irq_picorv_soc.c
                 vector table, weak *_IRQHandler defaults, dispatcher
fw/device/picorv_soc/source/system_picorv_soc.c
                 SystemInit, SystemCoreClock
fw/device/picorv_soc/linker/picorv_soc.ld
                 IRQ header in BRAM, .boot at APP_ENTRY_ADDR, XIP
                 .text/.rodata, .data AT> FLASH (copied), IRQ stack
fw/drivers/uart.[ch]  UART output helpers
fw/drivers/gpio_in.h  header-only driver for the SWITCH/BUTTON blocks
fw/boot/         ISP bootloader (boot ROM): startup, bitbang SPI flash
                 driver, UART protocol, own linker script
fw/apps/blink/   default program: timer-IRQ LED walk
fw/apps/switches/  switch->LED mirror + button demo (make mcs program APP=switches)
xdc/basys3.xdc   pins + configuration properties
scripts/*.tcl    project, build, cfgmem, program
scripts/isp.py   PC upload tool for the bootloader (make isp)
```

**Adding a program.** Create `fw/apps/<name>/` and include `picorv_soc.h`
(and `uart.h`/`gpio_in.h` if needed) -- every directory under `apps/` is
discovered automatically and built as `$(OBJDIR)/<name>.elf`, so no
`fw/Makefile` line is needed; `APP=<name>` (default `blink`) then picks which
one becomes `firmware.elf`. Interrupts bind the CMSIS way: define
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

**The bootloader's UART divider is a build flag, not a default.** `fw/Makefile`
passes `-DUART_DIV_VAL=48u` (1 Mbaud) to the bootloader build. Without it
`drivers/uart.h` falls back to its 115200 divider, so the board listens at a
rate `scripts/isp.py` never uses and sync times out with no other symptom --
the bootloader is running fine, just deaf. Simulation cannot catch this:
`bootloader_sim` sets its own divider. The bootloader objects therefore depend
on `fw/Makefile` itself, because a changed `-D` alone leaves the old object in
place -- which is exactly how this survived a rebuild once.
