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

`make simspi` (`sim/tb_spi_master.v`) drives `rtl/spi_master.v` directly: 59
checks, 0 errors. The first 30 are the byte path's, unchanged by the FIFO/burst
revision (reset values, DIV/CTRL, all four SPI modes' edge timing, the blocking
`DATA` write). The rest cover the burst path: `TXW` bytes reach the wire in
memory order with no gap in `SCK` between FIFO bytes or across two `TXW`s, the
byte path's responses never enter the RX FIFO, `RXN` clocks exactly N bytes and
clears stale ones, `RXW` returns bytes in memory order (first byte in
`[7:0]`) and blocks on an empty FIFO, and test 13, backpressure: with nobody
popping, the engine stops at a full FIFO (32 queued, 32 still owed by `RXN`)
and a late consumer then receives all 64 bytes in order. `make simspi` also runs
`sim/tb_spi_stress.v`: the SD block read (`RXN`=512, 128 `RXW` pops) with a
consumer that pauses at random for up to ~4000 clocks, at `DIV` 0, 1, 2, 3 and
8, every word checked byte-exact. It covers what the exact tests leave out — a
divider other than 0 (the SCK tick is every cycle at `DIV`=0, which hid an
ungated TX-FIFO counter until `DIV`=8) and a consumer far behind — and fails
with the engine's backpressure removed (words skip ahead, bytes lost).

`make simdual`'s mode 5 (`dualcore_sd`) is the co-simulation of the same path:
the real `sdspi.c` against `sim/sdcard_model.v` through the burst path, with
the CPU on flash and the cache evicted before every step (details in
[Dual-core design](dual-core-design.md)). It is what reproduces the hang the
first hardware run found and what pins the fix.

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
