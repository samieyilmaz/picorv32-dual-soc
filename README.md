# PicoRV32 QSPI Boot-to-BRAM — Digilent Basys 3

A bare-metal PicoRV32 RISC-V soft-core that boots from the Basys 3's onboard
Quad-SPI flash and relocates itself into internal Block RAM for execution.

The reset vector points into a memory-mapped flash window, so the CPU's first
instructions are fetched over SPI. An assembly bootloader copies `.text`/`.data`
into BRAM, zeroes `.bss`, and jumps to `main()` — after which the flash is never
touched again and every instruction fetch is a single-cycle BRAM access.

## What it has to do

The original specification laid out five requirements. All five are verified
below, four in simulation and all five on hardware.

1. The FPGA configures itself from the onboard Quad-SPI flash on power-on or a
   **PROG** press.
2. The CPU fetches its reset instructions from a `.boot` section held in that
   flash.
3. The bootloader copies `.text` and `.data` into internal BRAM.
4. It zero-initialises `.bss` before the application starts.
5. Execution transfers from flash to BRAM, after which the flash is never read
   again.

## Memory map

| CPU address | Size | Target |
|---|---|---|
| `0x00000000`–`0x00007FFF` | 32 KB | BRAM: `.text`, `.data`, `.bss`, stack |
| `0x00400000`–`0x005FFFFF` | 2 MB | Flash window, read-only → physical flash `0x200000`–`0x3FFFFF` |
| `0x02000000` | 4 B | LED register, bits `[15:0]` → LD0–LD15 |
| `0x03000000` | 4 B | UART clock divider |
| `0x03000004` | 4 B | UART data |
| `0x04000000` | 4 B | `spimemio` config (quad / DDR / dummy cycles) |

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
- **Single-lane SPI reads.** Quad needs a device-specific quad-enable; since the
  flash is read only once at boot it buys nothing here. Enabling it later is a
  write to `0x04000000`, with no RTL change.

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
the CPU never reaches BRAM -- rather than reporting a missing file. Note also that the IDE writes its bitstream to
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

Press **btnC** to reset the CPU and reprint it. LD15 doubles as the CPU trap
indicator, so a steady LD15 means the core faulted rather than reached `main()`.

## Verification status

`make sim` drives the SoC against picosoc's behavioural flash model and asserts
the full requirement chain. Measured results:

| Requirement | Evidence |
|---|---|
| 2. reset fetch from flash | first instruction fetch at `0x00400000` |
| 3. copy `.text`/`.data` to BRAM | `.data` canary reads back `0xc0ffee00` |
| 4. zero `.bss` | `.bss` canary reads back `0x00000000` |
| 5. execute from BRAM | enters BRAM at `0x00000098`, never refetches from flash |

Requirement 1 needs the real FPGA configuration engine, so it is the one item
simulation cannot cover.

Confirmed on hardware (Basys 3 Rev D): the board boots from flash and prints
the banner above, verifying all five requirements end to end. The UART
decoding cleanly also confirms the 50 MHz MMCM output, and `STARTUPE2` CCLK
skew -- the one risk simulation could not model -- proved to be a non-issue.

Implementation results: **WNS +5.892 ns** at 50 MHz, 1332 LUTs (6.4 % of 20800),
843 registers, **8 RAMB36E1** (the 32 KB, correctly inferred as block RAM rather
than LUTRAM). Compressed bitstream is 426 KB, comfortably below the 2 MB the
payload sits above.

Boot takes 764 flash reads / ~1.4 ms for a 544-byte payload — roughly 20 ms for
an 8 KB one. Not instant, but well below the threshold of noticing.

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

## Layout

```
vivado/            IDE project, generated by "make project" (untracked)
build/             ALL generated output: firmware, simulation, bitstream, mcs
rtl/top.v        MMCME2_BASE, reset, STARTUPE2, QSPI IOBUFs, pin ports
rtl/soc.v        CPU + address decode + peripherals
rtl/bram.v       32 KB byte-write-enabled block RAM
rtl/vendor/      picorv32.v, spimemio.v, simpleuart.v  (unmodified upstream)
sim/tb_soc.v     boot-to-BRAM functional test
fw/boot.S        reset handler: copy to BRAM, zero .bss, jump
fw/link.ld       FLASH/BRAM regions, AT> FLASH, _stack_top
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
