# Verification status

What is checked in simulation, what has run on the board, and the size and speed of
the current build.

## Overview

| Target | Checks | Simulator |
|---|---|---|
| `make simcache` | flash cache | Icarus Verilog |
| `make simarb`, `make simarb3` | the flash miss arbiter; the 3-master arbiter | Icarus Verilog |
| `make simbusfault`, `make simgpio`, `make simseg7`, `make simspi`, `make simi2c` | one peripheral each | Icarus Verilog |
| `make simipc` | IPC block and `arb2` with two bus masters | Icarus Verilog |
| `make simdma` | DMA engine against a mock bus | Icarus Verilog |
| `make simsd` | the real `sdspi.c` against a software SD card | runs on the PC |
| `make simisp` | the whole SoC: an upload over the UART | Verilator |
| `make simdual` | the whole SoC: both cores running five real programs | Verilator |
| `make simbench` | the whole SoC: CoreMark and Dhrystone | Verilator |
| `python3 tools/isp.py --selftest` | the upload tool against a simulated board | runs on the PC |

Every target ends with `RESULT: PASS` or fails. After a change to the RTL run the
block's own test, then `make simisp simdual`.

## The bootloader, end to end

`make simisp` (`sim/soc/tb_isp.v`) runs the programmer end to end against a
writable flash model (`sim/flash/spiflash_rw.v`) at the real 1 Mbaud divider
(UART_DIV=48; a bit is DIV+2 clocks), so the receive loop's actual margin is
exercised. The "bootloader" under test is the hardware ISP bootloader
(`rtl/boot/bootfsm.v`): both tiles are held in reset while it owns the wire, and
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
   check 11b.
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

## Single blocks

`make simcache` (`sim/flash/tb_flash_cache.v`, a standalone unit testbench for
`flash_cache` with its own `simcache` Makefile target) drives the cache
directly rather than through the whole SoC: 189 checks, 0 errors, covering
cold fill, intra-line hits, 4-way associativity within a single set,
interleaved aliasing streams that all stay resident, and reset clearing every
valid bit.

`make simbusfault` (`sim/soc/tb_busfault.v`) drives `rtl/soc/busfault.v` directly,
independent of the full SoC: 46 checks, 0 errors, covering first-fault-wins
latching, `ADDR`/`INFO` for read, write and instruction-fetch faults, W1C
semantics on both `PEND` bits, set-wins-over-clear, and combinational reads
with no side effects. The load-bearing one is the first: a single one-cycle
fault sets `PEND[0]` and leaves the overflow bit `PEND[1]` clear, proving the
once-per-transaction strobe contract `rtl/soc/tile.v` establishes actually holds
(a contrasting case in the same test drives a deliberately-too-long, two-cycle
strobe and confirms *that* does trip overflow, showing the check is
meaningful rather than vacuous).

`make simspi` (`sim/spi/tb_spi_master.v`) drives `rtl/spi/spi_master.v` directly: 63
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
`sim/spi/tb_spi_stress.v`: the SD block read (`RXN`=512, 128 `RXW` pops) with a
consumer that pauses at random for up to ~4000 clocks, at `DIV` 0, 1, 2, 3 and
8, every word checked byte-exact. It covers what the exact tests leave out — a
divider other than 0 (the SCK tick is every cycle at `DIV`=0, which hid an
ungated TX-FIFO counter until `DIV`=8) and a consumer far behind — and fails
with the engine's backpressure removed (words skip ahead, bytes lost).

`make simarb3` (`sim/bus/tb_arb3.v`) and `make simdma` (`sim/dma/tb_dma.v`) test the
3-master arbiter and the DMA engine on their own, `make simdual`'s mode 4 the
engine on the SoC; what each covers, and the mutations they catch, is in
[DMA engine](dma-design.md#verification).

`make simseg7` (`sim/seg7/tb_seg7.v`) drives `rtl/seg7/seg7.v` directly, same
standalone pattern: 550 checks, 0 errors, covering reset blanking of the
pads (including the window before the first scan strobe, and that the panel
stays dark while nothing is written), `DATA` read-back with all 32 bits real
and byte-wise `wstrb`, the round-robin anode phase sequence with digit 0 =
rightmost byte, all 256 raw byte values reaching the pads inverted and in
order (bit 7 = DP), and that pads hold steady within a digit period — a
`DATA` write lands only at the next strobe. The font itself is firmware
(`fw/devices/seg7/`) and was checked on the host against the expected
patterns for decimal, hex, decimal points, saturation and raw digits.

`make simgpio` (`sim/gpio/tb_gpio.v`) drives `rtl/gpio/gpio.v` directly with two instances,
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

## Both cores on the SoC

`make simdual` runs five firmware images from `fw/dualcore/` on the complete SoC:
the first two-core program, core 1 stopped in the middle of a transfer, peripheral
ownership, the mutex/semaphore/queue/message-pool/log-ring test, and the DMA engine
used by both cores. See [Dual-core design](dual-core-design.md#verification).

## Not covered in simulation

There is no SoC-level test of the SD driver's stream states with a stalling CPU, or
of the card-to-display stream on the wire any more: the two images that did that
(`dualcore_sd`, `dualcore_sd2lcd`, with `sim/sdcard/sdcard_model.v` as the card) were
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

Of the example programs none is simulated; they are checked on the board.

## On the board

Basys 3 Rev D:

| What | Result |
|---|---|
| configuration from the flash at power-on, and the boot sequence | works |
| upload over the UART, erase, refusal to start an erased app | works; the CRC read back matches |
| `blink`, `seg7`, `switches`, `heap` | work |
| `muldiv` | all seven MUL/MULH/DIV/REM cases match, with division by zero and `INT32_MIN / -1` |
| `st7789`, `slideshow` | work, with a display on JA and an SD card on JB; 39 ms a picture |
| `audio_dac` | works, with an MCP4725 and an SD card on JB |
| `dualcore`, `dualcore_stop`, `dualcore_own`, `dualcore_sync`, `dualcore_dma` | pass |
| CoreMark and Dhrystone on one core and on both | valid runs, [below](#benchmarks) |

All rows but the benchmarks were run with bitstreams of the open-source flow (yosys,
nextpnr, prjxray) the project used before Vivado; it is in the git history
(`flow/oss/`), and design records that mention `make ossbit` mean it. The benchmarks
ran on a Vivado build. The examples have not been repeated with it.

## Implementation results

`make bit`, Vivado 2026.1; details in `build/utilization.rpt` and `build/timing.rpt`:

- **50 MHz met**, WNS 0.306 ns, WHS 0.042 ns (`flow/vivado/build.tcl` fails the build
  otherwise)
- **11,523 slice LUTs (55 %), 6,430 slice registers (15 %)**
- **39.5 block RAM tiles** of 50: per core 32 KB RAM, 32 KB heap and an 8 KB flash
  cache, and the 8 KB mailbox RAM
- **8 DSP48E1**, the two cores' multipliers
- compressed bitstream 1,330,828 bytes, below the app region at 2 MB

## Benchmarks

CoreMark 1.0 and Dhrystone 2.1 (`fw/bench/`, [how to run them](build.md#benchmarks))
on a Basys 3 at 50 MHz, GCC 16.1.0. Every run took more than ten seconds and passed
the program's own checks. With both cores each one runs its own copy, so the
two-core figures are total throughput, not the speed of one task:

| | CoreMark `-O2` | CoreMark `-O3` | DMIPS `-O2` | DMIPS `-O3` |
|---|---|---|---|---|
| one core, code in flash | 33.75 | 31.93 | 13.01 | 13.07 |
| one core, code in RAM | 34.17 | 33.07 | 13.01 | 13.07 |
| both cores, code in flash | 66.45 | 64.62 | 26.01 | 26.13 |
| both cores, code in RAM | 68.34 | 66.15 | 26.01 | 26.13 |

That is 0.68 CoreMark/MHz and 0.26 DMIPS/MHz per core. Dhrystone was compiled with
`-fno-inline`, as its rules ask, and with the simple string functions of
`fw/bench/bench_str.c`, so it is on the low side of what the core can do.
