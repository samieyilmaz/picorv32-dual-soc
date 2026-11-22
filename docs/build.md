# Build

```
make            # firmware + ossbit (no Vivado needed)
make firmware   # every fw/examples/<name> program, each its own
                #                         -> build/fw/<name>.{elf,bin,hex,dis}
make trampoline_image # the boot ROM image -> build/fw/trampoline.{elf,bin,hex,dis}
                 # (the ISP protocol itself is rtl/bootfsm.v)
make simisp     # end-to-end UART programming test (hardware bootloader only;
                #  the uploaded "app" is a synthetic byte pattern, not a
                #  compiled program -- see [Verification status](verification.md))
make simcache   # standalone rtl/flash_cache.v unit test
make simarb     # flash miss arbiter, two caches (rtl/arb_flash.v)
make simgpio    # standalone rtl/gpio_in.v unit test
make simgpioout # standalone rtl/gpio_out.v unit test (SET/CLR/XOR)
make simbusfault # standalone rtl/busfault.v unit test
make simseg7    # standalone rtl/seg7.v unit test
make simspi     # rtl/spi_master.v unit test + randomised RX burst stress
make simi2c     # standalone rtl/i2c_master.v unit test
make simipc     # IPC block + its arb2, two bus-functional masters
make simarb3    # standalone 3-master arbiter test (rtl/arb3.v)
make simdma     # standalone DMA engine test against a mock bus
make simdual    # both cores on the real SoC, the two-core firmware images
make simsd      # the real sdspi.c driver against a software SD card on the host
make bit        # synth + impl, bootloader baked in -> build/top.bit
make ossbit     # same bitstream with open-source tools -> build/top_oss.bit
make ossprogram # load build/top_oss.bit over JTAG (volatile; flash untouched)
make ossflash   # write build/top_oss.bit to flash over JTAG, read-back verified
make mcs        # BITSTREAM ALONE   -> build/top.mcs
make program    # write flash over JTAG (bitstream only -- never firmware)
make isp        # upload the app over UART (PORT=/dev/ttyUSB1)
make ispclear   # erase the app region only over UART (no upload)
make ispwipe    # erase the whole 4 MB flash chip over UART (bitstream included)
```

The default `make` needs no Vivado: it builds the firmware and the open-source
bitstream (see [Building without Vivado](#building-without-vivado)). The Vivado
targets (`bit`, `mcs`, `program`) need Vivado; override `VIVADO_DIR` (top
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
full newlib — see [Heap BRAM](peripherals.md#heap-bram) for how to build newlib-nano,
and for why that fallback was removed.

`APP` picks which `fw/examples/<name>/` program `make isp` uploads (default
`blink`); it's a normal make variable, passed straight through by `firmware`,
so e.g. `make isp APP=switches` uploads the switches demo without
touching either Makefile. Every example builds its own
`build/fw/<name>.bin/.hex/.dis` -- there is no shared
`firmware.bin` for APP changes to clobber. `make simgpio` mirrors `make simcache` (above): a
standalone testbench (`sim/tb_gpio_in.v`) that drives `rtl/gpio_in.v`
directly, independent of the full SoC and of any firmware build. `make
simbusfault` is the same pattern again, for `rtl/busfault.v`
(`sim/tb_busfault.v`), and `make simseg7` for `rtl/seg7.v`
(`sim/tb_seg7.v`).

**Every generated file lands in `build/`; the repository root and the source
directories stay clean.** `make clean` removes the firmware and simulation
output; `make distclean` removes it entirely.

## Building without Vivado

`make ossbit` runs yosys, nextpnr (himbaechel, xilinx uarch), prjxray and
`xc7frames2bit` instead of `flow/vivado/build.tcl`; `flow/oss/oss.mk` lists the
tool prefix it expects (`OXC7`, default `~/prog/openxc7`) and how each piece
was built. `make ossprogram` loads the result over JTAG with openFPGALoader. The tool
setup, the versions used and the bitstream compression are described in
[Open-source flow](open-source-flow.md).

Verified on a Basys 3 with this flow: the MMCM (100 → 50 MHz) and
`STARTUPE2` (flash clock) both work, the UART bootloader syncs, the app
region erases/writes/CRC-verifies, an app executes in place from flash, and
the board configures itself from flash after a power cycle.

`xc7frames2bit` does not compress, so its image is a fixed 2,191,964 bytes
for this device -- ~94 KB past the 2 MB the flash layout reserves below the
app region. `flow/oss/xc7compress.py` rewrites the frame transfer with
multi-frame writes (the mechanism Vivado's `COMPRESS TRUE` uses), giving
1,405,968 bytes in the current two-core build -- comfortably below the 2 MB
app-region boundary, so a bitstream and an app coexist. It checks its own
output against a model of the frame pipeline, and
the packet shapes come from a Vivado-built image of the same device.

One limit to know about: **no timing gate and no `CONFIG_*` properties.**
nextpnr prints its own Fmax estimate (`build/oss/pnr.log`; 71.03 MHz in the
current two-core build, against the 50 MHz target) instead of build.tcl's
WNS/WHS check, and ignores
`set_false_path` and the `CONFIG_MODE`/`CONFIGRATE`/`COMPRESS` lines in
`board/basys3/basys3.xdc`, so the flash is read in the power-on default mode rather
than SPIx4.

`make ossflash` also writes the image to flash over JTAG and read-back
verifies it.

## Programming the flash

```
make bit mcs program
```

Then set **JP1 to QSPI** and press **PROG** (or run `boot_hw_device` over JTAG
to trigger the same reconfiguration without touching the board).

**JTAG carries the bitstream only, never firmware.** The MCS packs
`build/top.bit` and nothing else -- the app payload is the bootloader's
responsibility (`make isp`, see [In-system programming](in-system-programming.md)). Two consequences:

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
