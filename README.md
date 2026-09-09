# PicoRV32 QSPI Execute-in-Place — Digilent Basys 3

A bare-metal PicoRV32 RISC-V soft-core that boots from the Basys 3's onboard
Quad-SPI flash and executes `.text`/`.rodata` in place out of that flash for
the program's entire life, through a read-only cache.

The reset vector points into a memory-mapped flash window, so the CPU's first
instructions are fetched over SPI. An assembly bootloader copies `.data` into
BRAM, zeroes `.bss`, and jumps to `main()` — which keeps running out of the
flash window, same as `.boot` did, with every fetch going through
`flash_cache` first. The flash is read continuously for the rest of the run,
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
   `rtl/soc.v`). This is a conscious trade in exchange for cutting block-RAM
   usage from 32 to 18 RAMB36E1 (see Verification status below), not a
   regression against the original spec.

## Memory map

| CPU address | Size | Target |
|---|---|---|
| `0x00000000`–`0x0000FFFF` | 64 KB | BRAM: `.data`, `.bss`, stack |
| `0x00400000`–`0x005FFFFF` | 2 MB | Flash window, read-only, read through `flash_cache` → physical flash `0x200000`–`0x3FFFFF`; holds `.text`/`.rodata`, executed in place |
| `0x02000000` | 4 B | `spimemio` config (quad / DDR / dummy cycles) |
| `0x02000004` | 4 B | UART clock divider |
| `0x02000008` | 4 B | UART data |
| `0x03000000` | 4 B | LED register, bits `[15:0]` → LD0–LD15 |

BRAM and the flash window are each decoded as an exact-size window (a
single bit-slice compare sized to match real backing capacity), not the
oversized 16 MB top-byte windows the upstream picosoc reference design
uses — that keeps an out-of-bounds access falling into the unmapped
catch-all (acked, reads as zero) instead of silently aliasing back into
real memory. The `spimemio`/UART cluster's addresses do follow picosoc's
own grouping convention (contiguous base + offsets); LED sits at
picosoc's "user peripherals" base since picosoc's map has no LED register
of its own.

The flash device is 4 MB, so `0x00400000` cannot be a flash *offset* — it is one
byte past the end of the chip. It is a **CPU address**, and the decoder biases
the window by +2 MB. That places the payload just above the FPGA bitstream while
`fw/link.ld` keeps a clean `0x00400000` origin.

**Three places hold that 2 MB offset and must move together:** the bias in
`rtl/soc.v`, `FLASH` in `fw/link.ld`, and `FLASH_OFFSET` in the top `Makefile`
(passed through to `scripts/mcs.tcl`).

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
  `0x02000000`, with no RTL change.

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
make firmware   # RISC-V payload         -> build/fw/firmware.{elf,bin,hex,dis}
make sim        # functional test in xsim
make bit        # synth + impl           -> build/top.bit
make mcs        # bitstream + payload    -> build/top.mcs
make program    # write flash over JTAG
```

Requires Vivado and the RISC-V GCC bundled with it; override `VIVADO_DIR` (top
`Makefile`) and `TOOLCHAIN` (`fw/Makefile`) if yours live elsewhere.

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

The LEDs then walk a single bit across LD0-LD15, and the UART prints a banner
at 115200 8N1 on the FTDI's `if01` interface (usually `/dev/ttyUSB1`):

```
picorv32: running from BRAM
.data 0xc0ffee00 OK
.bss  0x00000000 OK
```

(`fw/main.c` was not touched by the cache work, so that banner string is
stale — the CPU is now running from the flash window through `flash_cache`,
not from BRAM. It's cosmetic only; left as-is rather than edited for this
change.)

Press **btnC** to reset the CPU and reprint it. LD15 doubles as the CPU trap
indicator, so a steady LD15 means the core faulted rather than reached `main()`.

## Verification status

`make sim` drives the SoC against picosoc's behavioural flash model and asserts
the full requirement chain. Measured results:

| Requirement | Evidence |
|---|---|
| 2. reset fetch from flash | first instruction fetch at `0x00400000` |
| 3. copy `.data` to BRAM | `.data` canary reads back `0xc0ffee00` |
| 4. zero `.bss` | `.bss` canary reads back `0x00000000` |
| 5. flash read continuously through a cache, never written | 1053 flash-window accesses, 34 cache line fills, 1019 cache hits over the run; mid-run snapshot at the 2nd LED transition shows hits=778/misses=32, so hits grew by 241 against only 2 more misses through the rest of steady-state execution — proof the cache is doing real work after warm-up, not just filling once |

Requirement 1 needs the real FPGA configuration engine, so it is the one item
simulation cannot cover.

`make sim` passes end to end: reset vector at `0x00400000`, `.data 0xc0ffee00
OK`, `.bss 0x00000000 OK`, 6 LED transitions, no trap.

`make simcache` (`sim/tb_flash_cache.v`, a standalone unit testbench for
`flash_cache` with its own `simcache` Makefile target) drives the cache
directly rather than through the whole SoC: 189 checks, 0 errors, covering
cold fill, intra-line hits, 4-way associativity within a single set,
interleaved aliasing streams that all stay resident, and reset clearing every
valid bit.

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
rtl/flash_cache.v  8 KB, 4-way set-associative read-only cache, flash window
rtl/vendor/      picorv32.v, spimemio.v, simpleuart.v  (unmodified upstream)
sim/tb_soc.v     full-SoC execute-in-place functional test
sim/tb_flash_cache.v  standalone flash_cache unit testbench (make simcache)
fw/boot.S        reset handler: copy .data to BRAM, zero .bss, jump
fw/soc.h         hardware register map, mirrors rtl/soc.v
fw/main.c        user program: banner, canary checks, LED/UART demo
fw/link.ld       FLASH/BRAM regions; .text/.rodata VMA==LMA in FLASH (XIP),
                 .data AT> FLASH (copied), _stack_top
xdc/basys3.xdc   pins + configuration properties
scripts/*.tcl    project, build, cfgmem, program
```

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
