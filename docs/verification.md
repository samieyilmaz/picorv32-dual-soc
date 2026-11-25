# Verification status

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

`make simisp` (`sim/tb_isp.v`) runs the programmer end to end against a
writable flash model (`sim/spiflash_rw.v`) at the real 1 Mbaud divider
(UART_DIV=48; a bit is DIV+2 clocks), so the receive loop's actual margin is
exercised. The "bootloader" under test is the hardware ISP bootloader
(`rtl/bootfsm.v`): both tiles are held in reset while it owns the wire, and
the ROM image is the trampoline (`fw/boot/trampoline.S`). The uploaded
"app" is a synthetic byte pattern generated inside the testbench, not a
compiled program -- this test is scoped to the wire protocol and the
bootloader's own behaviour, not to a real app executing afterward. All 42
checks pass. The run:

1. Starts from erased flash with no sync. The FSM is in its boot wait and
   no CPU is executing anywhere; what is asserted is that the tile never
   left reset and no fetch entered the flash window during the wait (the
   check samples early -- the real 2 s window is 100 M clocks, which the
   sim never sits through). The boot-timeout path itself -- canary read,
   release, or the LD14-blinking programmer -- is additionally covered by
   check 11b on both the FSM and, historically, the deleted C bootloader.
2. Syncs (consumed by the boot wait's concurrent UART poll) and checks
   `I`; a second sync burst sent once the FSM is really inside the
   command loop gets its one ACK too, with nothing else answered.
3. Gets NAKs for an out-of-range write, a bad CRC and a truncated frame --
   and a command letter sent *inside* the NAK drain must be swallowed with
   no reply (the hostile-host path).
4. Full-chip erase `F`: a wrong magic NAKs and erases nothing; the right
   magic ACKs and wipes the whole model -- the sentinel byte at physical
   `0x100000` and the bitstream region at physical 0 included, proving the
   erase really is full-chip and not just the app region.
5. Erases, writes the 8200-byte synthetic pattern in 256-byte frames, and
   matches both the `C` CRC and every flash byte.
6. Finds the sentinel byte below the app region untouched.
7. After `G`, sees the first flash-window fetch land at `0x08001000` with a
   structurally cold cache (it was inside the reset-held tile the whole
   boot) and the line fill completing through the flash arbiter.
8. Check 11b, the `'G'`-into-erased-app path: board reset, resync, erase
   the canary's sector, `'G'` -- the FSM must refuse the release and stay
   a programmer that still answers `'I'`.

It takes ~200 ms of sim time (the real, non-shrunk 20 ms idle windows
apply to every wait), about half a minute wall-clock. The same harness
with the mutation script (`tools/bootfsm_mutations.py`) is what the
design page's verification section records.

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

`make simspi` (`sim/tb_spi_master.v`) drives `rtl/spi_master.v` directly: 63
checks, 0 errors. The first 30 are the byte path's, unchanged by the FIFO/burst
revision (reset values, DIV/CTRL, all four SPI modes' edge timing, the blocking
`DATA` write). The rest cover the burst path: `TXW` bytes reach the wire in
memory order with no gap in `SCK` between FIFO bytes or across two `TXW`s, the
byte path's responses never enter the RX FIFO, `RXN` clocks exactly N bytes and
clears stale ones, `RXW` returns bytes in memory order (first byte in
`[7:0]`) and blocks on an empty FIFO, and test 13, backpressure: with nobody
popping, the engine stops at a full FIFO (32 queued, 32 still owed by `RXN`)
and a late consumer then receives all 64 bytes in order. A hold monitor runs under every test in all
four SPI modes (MOSI may not change in the same clock as a sampling edge of SCK),
and test 14 sends two words in mode 3, the display's. `make simspi` also runs
`sim/tb_spi_stress.v`: the SD block read (`RXN`=512, 128 `RXW` pops) with a
consumer that pauses at random for up to ~4000 clocks, at `DIV` 0, 1, 2, 3 and
8, every word checked byte-exact. It covers what the exact tests leave out — a
divider other than 0 (the SCK tick is every cycle at `DIV`=0, which hid an
ungated TX-FIFO counter until `DIV`=8) and a consumer far behind — and fails
with the engine's backpressure removed (words skip ahead, bytes lost).

`make simarb3` (`sim/tb_arb3.v`) and `make simdma` (`sim/tb_dma.v`) test the
3-master arbiter and the DMA engine on their own, `make simdual`'s mode 4 the
engine on the SoC; what each covers, and the mutations they catch, is in
[DMA engine](dma-design.md#verification).

There is no SoC-level test of the SD driver's stream states with a stalling CPU, or
of the card-to-display stream on the wire any more: the two images that did that
(`dualcore_sd`, `dualcore_sd2lcd`, with `sim/sdcard_model.v` as the card) were
removed. They had earned their keep -- one reproduced, in simulation, the RX FIFO
overflow that hung the first hardware run of the burst path, and pinned its fix --
so this is a coverage loss, not a tidy-up. What stands in for them: `make simsd`
runs the real `sdspi.c` against a software card on the host (stream states, the DMA
path, the display sink, failed transfers), `make simspi` has the FIFO's exact
backpressure test and the randomised stress, `dualcore_dma` (mode 4) moves a block of
the modelled card by DMA on the SoC, and the board runs of `slideshow` exercise the whole path on the real
card. What is no longer checked
anywhere automatically: the real driver, the real RTL and a CPU stalled by cache
misses together over many blocks, and the display wire during a card-to-display
frame.

`make simseg7` (`sim/tb_seg7.v`) drives `rtl/seg7.v` directly, same
standalone pattern: 550 checks, 0 errors, covering reset blanking of the
pads (including the window before the first scan strobe, and that the panel
stays dark while nothing is written), `DATA` read-back with all 32 bits real
and byte-wise `wstrb`, the round-robin anode phase sequence with digit 0 =
rightmost byte, all 256 raw byte values reaching the pads inverted and in
order (bit 7 = DP), and that pads hold steady within a digit period — a
`DATA` write lands only at the next strobe. The font itself is firmware
(`fw/devices/seg7/`) and was checked on the host against the expected
patterns for decimal, hex, decimal points, saturation and raw digits.

`make simgpio` (`sim/tb_gpio.v`) drives `rtl/gpio.v` directly with two instances,
a bidirectional bank (every pin may drive, no debounce, its pad modelled the way
`top.v` builds it) and a block with input-only pins and a 4-clock debounce: 65
checks, 0 errors, covering the reset values, the `OUT`/`SET`/`CLR`/`XOR` group
(only the written bits, only the enabled byte lanes, clipping to the width, `sel` low
is a no-op), `DIR` and its set/clear aliases with `OE_MASK` enforced, the
bidirectional pad (a driven pin reads back, an input follows the outside, flipping
`DIR` hands the pad over), per-pin rising/falling enables, sticky W1C `IRQ_PEND`,
an edge in the same cycle as a clear (the bit stays set), an enable written in the
very cycle of the edge it enables (the edge is caught), a pulse shorter than the
debounce period (filtered) against a long one (one edge), and the unused part of
the window. Four deliberate breakages were each caught: a `DIR` that ignores
`OE_MASK`, edge detection against the stale enables, a clear that wins over a set,
and a debounce that samples every clock.

Confirmed on hardware (Basys 3 Rev D): the board boots from flash and prints
the banner above, verifying all five requirements end to end. The UART
decoding cleanly also confirms the 50 MHz MMCM output, and `STARTUPE2` CCLK
skew -- the one risk simulation could not model -- proved to be a non-issue.

## The two-core design (current build)

The implementation results below were written against the single-core XIP
build, before `soc.v` was split into the uncore plus two CPU tiles (the
dual-core steps in [Dual-core plan](dual-core-plan.md)). They stay as the
history of that change — including their `soc_i/ram/mem_reg` and
`soc_i/fcache/data_mem_reg` module paths, which no longer exist: the memories
and the cache are now instantiated per tile in `rtl/tile.v`.

The current build's numbers (open-source flow, `make ossbit`; sources
`build/oss/synth.log` and `build/oss/pnr.log` at the top of the tree):

- **Fmax 51.81 MHz, PASS at the 50 MHz target**, with a thin margin (nextpnr's own
  estimate, not a WNS/WHS gate — see the no-sign-off limit in
  [Build](build.md#building-without-vivado)). The router is not deterministic across
  small edits: this design has come out anywhere from 50 to 63 MHz, and the build
  just before the GPIO blocks were unified gave 56.79 MHz, so read it as "meets
  50 MHz", not as a number
- **38 RAMB36E1** of the device's 50: per tile 32 KB main BRAM + 32 KB heap
  and an 8 KB flash cache, and the 8 KB mailbox RAM (12 spare). The boot ROM
  holds a ~40-word image and yosys keeps it in distributed logic
- **8 DSP48E1** — the fast multiplier's partial-product tree, now one per
  tile's `pcpi_fast_mul`
- **6,603 slice registers, 21,136 slice LUTs** per nextpnr — the LUT total is
  counted against the aliased xc7a50t die's site list, so the percentage is
  not meaningful (see [Open-source flow](open-source-flow.md#limits))
- bitstream: uncompressed 2,191,964 B; **compressed (`xc7compress.py`)
  1,357,750 B**, well below the 2 MB app-region boundary

On hardware (Basys 3 Rev D) the 40-RAMB36 bitstream configures from flash
after a power cycle, and the single-core examples that need no extra
hardware (blink, seg7, switches, muldiv, heap) plus both two-core test
images (dualcore, dualcore_sync) pass; the later board runs (SPI burst
path, DMA, the single-core DMA slideshow) are recorded in
[Peripherals](peripherals.md), [DMA engine](dma-design.md) and
[Dual-core design](dual-core-design.md).

## Implementation results with the 64 KB BRAM / 8 KB flash cache (single-core era)

**WNS +6.553 ns, WHS +0.036 ns** at 50 MHz (previously WNS +6.505 ns, WHS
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
then blink at the full ~1.02 Mbaud. The board reports the flash's JEDEC ID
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
(`fw/sdk/cmake/picorv-sdk-toolchain.cmake`). `ENABLE_MUL` is left off:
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
