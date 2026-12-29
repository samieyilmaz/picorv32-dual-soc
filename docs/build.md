# Build

```
make            # firmware + bit
make firmware   # every fw/examples/<name> program, each its own
                #                         -> build/fw/<name>.{elf,bin,hex,dis}
make trampoline_image # the boot ROM image -> build/fw/trampoline.{elf,bin,hex,dis}
                 # (the ISP protocol itself is rtl/boot/bootfsm.v)
make simisp     # end-to-end UART programming test (hardware bootloader only;
                #  the uploaded "app" is a synthetic byte pattern, not a
                #  compiled program -- see [Verification status](verification.md))
make simcache   # standalone rtl/flash/flash_cache.v unit test
make simarb     # flash miss arbiter, two caches (rtl/bus/arb_flash.v)
make simgpio    # standalone rtl/gpio/gpio.v unit test (OUT group, DIR, pad, edges, debounce)
make simbusfault # standalone rtl/soc/busfault.v unit test
make simseg7    # standalone rtl/seg7/seg7.v unit test
make simspi     # rtl/spi/spi_master.v unit test + randomised RX burst stress
make simi2c     # standalone rtl/i2c/i2c_master.v unit test
make simipc     # IPC block + its arb2, two bus-functional masters
make simarb3    # standalone 3-master arbiter test (rtl/bus/arb3.v)
make simdma     # standalone DMA engine test against a mock bus
make simdual    # both cores on the real SoC, the two-core firmware images
make simsd      # the real sdspi.c driver against a software SD card on the host
make simbench   # CoreMark and Dhrystone on one core and on both, simulated
make bench      # build one of them for the board -> build/bench/ (see below)
make bit        # synth + impl, bootloader baked in -> build/top.bit
make mcs        # BITSTREAM ALONE   -> build/top.mcs
make program    # write flash over JTAG (bitstream only -- never firmware)
make isp        # upload the app over UART (PORT=/dev/ttyUSB1)
make ispclear   # erase the app region only over UART (no upload)
make ispwipe    # erase the whole 4 MB flash chip over UART (bitstream included)
```

The default `make` builds the firmware and the bitstream. The bitstream
targets (`bit`, `mcs`, `program`) need Vivado, either on `PATH` or named by
`VIVADO_DIR=<install directory>`. The RISC-V toolchain has no hardcoded
path: set the `PICORV_TOOLCHAIN` environment variable to its `bin` dir (or
pass `-DTOOLCHAIN_DIR=...` directly), or just have a `riscv64-unknown-elf-gcc`
on `PATH` — configure fails with a clear message if none of the three is
found. **Whatever toolchain you point at must target `rv32im`/`ilp32`**
(`-march=rv32im -mabi=ilp32`, matching `CMAKE_C_FLAGS` in
`fw/sdk/cmake/picorv-sdk-toolchain.cmake`): 32-bit, integer multiply/divide, no
compressed instructions, soft-float — picorv32's `COMPRESSED_ISA`
and `ENABLE_FAST_MUL`/`ENABLE_DIV` are set to match this exactly (see
`rtl/soc/tile.v`), and there is no hardware float unit at all, so a toolchain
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
standalone testbench (`sim/gpio/tb_gpio.v`) that drives `rtl/gpio/gpio.v`
directly, independent of the full SoC and of any firmware build. `make
simbusfault` is the same pattern again, for `rtl/soc/busfault.v`
(`sim/soc/tb_busfault.v`), and `make simseg7` for `rtl/seg7/seg7.v`
(`sim/seg7/tb_seg7.v`).

**Every generated file lands in `build/`; the repository root and the source
directories stay clean.** `make clean` removes the firmware and simulation
output; `make distclean` removes it entirely.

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
down. btnR is deliberately left un-interrupted (`GPIO_EDGE_NONE`):
`main()` polls its `DATA` bit instead, blanking all the LEDs while it is
held, to demonstrate the polled path alongside the interrupt-driven one.

Press **btnC** to reset the CPU; the app restarts after the bootloader's 2 s
window. LD15 doubles as the CPU trap indicator, so a steady LD15 means the core
faulted rather than reached `main()`.

## Benchmarks

`fw/bench/` holds CoreMark and Dhrystone 2.1, both unmodified in `vendor/`, and
their ports. They have a build script of their own (`fw/bench/build.sh`), because
the compiler options are part of the result. Each runs on one core, or on both
with a copy per core, and the measured code sits either in the flash, behind the
cache, or in the heap RAM:

```
make bench BENCH=coremark BENCH_CPU=picorv32x2 BENCH_MEM=ram BENCH_OPT=O2
python3 tools/isp.py --port /dev/ttyUSB1 build/bench/picorv32x2-coremark-ram-O2.bin
```

`BENCH` is `coremark` or `dhrystone`, `BENCH_CPU` is `picorv32` (one core) or
`picorv32x2`, `BENCH_MEM` is `flash` or `ram`. The result is printed on the UART
at 115200 baud, ten to twenty-five seconds after the program starts. The build needs
`PICORV_TOOLCHAIN` to be set. `make simbench` runs every combination on the
simulated SoC, for far shorter than CoreMark's rules ask. Measured results are in
[Verification status](verification.md#benchmarks).
