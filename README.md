# picorv32-dual-soc

A dual-core RISC-V system on a chip for the Digilent Basys 3 (Artix-7 XC7A35T),
built around two [PicoRV32](https://github.com/YosysHQ/picorv32) cores. Programs run
in place from the board's QSPI flash through a small cache, and are uploaded over
the USB cable by a bootloader made of logic, not software.

![Block diagram of the SoC](docs/assets/diagrams/system.en.svg)

## Features

- **Two identical cores**, rv32im at 50 MHz. Each has its own 32 KB RAM, 32 KB heap
  and 8 KB 4-way flash cache, so one core does not slow the other down.
- **Inter-core block:** 16 hardware locks, two FIFOs, a doorbell, 8 KB of shared RAM
  and per-peripheral ownership enforced in hardware. On top of it a C API with
  mutexes, semaphores, queues, a message pool and a log ring.
- **Hardware bootloader** (`rtl/boot/bootfsm.v`): erases, writes and CRC-checks the
  program over the UART while both cores are held in reset.
- **DMA engine:** four channels between the shared RAM and the SPI FIFOs. It moves
  240x240 pictures from an SD card straight to a display in 39 ms each.
- **Peripherals:** UART, GPIO with debounce and edge interrupts, two SPI masters, I2C,
  7-segment scanner, and a recorder for accesses to unmapped addresses.
- **C SDK** with drivers, a linker script and CMake helpers, drivers for an ST7789
  display, SD cards (FatFs) and an MCP4725 DAC, and eight example programs.
- **Tests** for every block and for the whole SoC, with Icarus Verilog and Verilator.

| Vivado 2026.1, XC7A35T | Used |
|---|---|
| LUTs | 11,523 (55 %) |
| Registers | 6,430 (15 %) |
| Block RAM | 39.5 of 50 |
| DSP | 8 |
| Clock | 50 MHz, met with 0.306 ns to spare |

CoreMark on the board: 34.2 on one core, 68.3 on both
([all results](docs/verification.md#benchmarks)).

## Quick start

You need a Basys 3, Vivado, an rv32im/ilp32 bare-metal GCC with newlib-nano, CMake and
Python 3 with `pyserial`. [Getting started](docs/getting-started.md) goes through it
step by step.

```
export PICORV_TOOLCHAIN=<toolchain>/bin
export PICORV_NEWLIB_NANO=<toolchain>/riscv32-unknown-elf/lib

make firmware       # all example programs and the boot ROM image
make bit mcs        # the bitstream, with Vivado
make program        # write it to the flash over JTAG
make isp APP=blink  # upload a program over the UART; press btnC when asked
```

The tests need neither a board nor Vivado (`simisp` and `simdual` need the RISC-V GCC):

```
make simcache simspi simdma     # single blocks
make simisp                     # an upload, end to end
make simdual                    # both cores running real programs
```

All targets are listed in [Build and program](docs/build.md).

## Documentation

| Page | Contents |
|---|---|
| [Getting started](docs/getting-started.md) | from a fresh machine to a running program |
| [Build and program](docs/build.md) | make targets, writing the flash, benchmarks |
| [Architecture](docs/architecture.md) | modules, bus, clock and reset, CPU configuration, interrupts |
| [Memory map](docs/memory-map.md) | every address, and why nothing is mapped at 0 |
| [Peripherals](docs/peripherals.md) | registers, pins and drivers |
| [Software](docs/software.md) | the SDK, memory sections, interrupts, writing a program |
| [Boot and flash layout](docs/boot-and-flash.md) | from power-on to `main()` |
| [In-system programming](docs/in-system-programming.md) | the UART protocol |
| [Verification status](docs/verification.md) | what is tested, in simulation and on the board |
| [Limitations](docs/limitations.md) | what the design does not do |
| [Bring-up notes](docs/bring-up.md) | board problems found on the way |

Design records: [dual-core design](docs/dual-core-design.md) and
[its implementation plan](docs/dual-core-plan.md), [DMA engine](docs/dma-design.md),
[hardware bootloader](docs/boot-fsm-design.md), [flash cache](docs/flash-cache.md).

`make docs` builds the same pages as a website in `build/site/`, in English and partly
in Turkish; `make docs-serve` previews it. The diagrams come from
`tools/docs/diagrams.py`.

## Repository layout

| Path | Contents |
|---|---|
| `rtl/` | the hardware, one directory per block; `soc/` puts the system together, `vendor/` is third-party |
| `board/basys3/` | top level and pin constraints |
| `fw/sdk/` | the SDK: `hal/` drivers, `picorv32/` CPU support, `picorv_soc/` registers and addresses |
| `fw/devices/` | drivers for external chips |
| `fw/examples/` | `blink`, `switches`, `seg7`, `muldiv`, `heap`, `st7789`, `slideshow`, `audio_dac` |
| `fw/dualcore/`, `fw/boot/` | two-core test programs; the boot ROM |
| `fw/bench/` | CoreMark and Dhrystone |
| `sim/` | testbenches, in the same layout as `rtl/` |
| `flow/vivado/` | Vivado scripts |
| `tools/` | `isp.py`, the upload tool; documentation tools |
| `docs/` | documentation |

Everything generated goes to `build/`.

## Third-party code

Kept unmodified, each under its own licence:

| Where | What | Licence |
|---|---|---|
| `rtl/vendor/`, `sim/vendor/` | `picorv32`, `spimemio`, `simpleuart` and the flash model from [YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) | ISC, in each file |
| `fw/devices/vendor/fatfs/` | [FatFs](http://elm-chan.org/fsw/ff/) R0.16 | FatFs licence (BSD-style), in `ff.c` |
| `fw/bench/vendor/coremark/` | [CoreMark](https://github.com/eembc/coremark) | Apache 2.0 with EEMBC's terms on the name, `LICENSE.md` |
| `tools/docs/iframe-worker-shim.js` | [iframe-worker](https://github.com/squidfunk/iframe-worker), for the offline documentation | MIT |
| `fw/bench/vendor/dhrystone/` | Dhrystone 2.1 by Reinhold P. Weicker, from netlib | published without a licence text |

`sim/flash/spiflash_rw.v` is derived from the picorv32 flash model (ISC), and the
8x8 font in `fw/devices/st7789/` from the public-domain `font8x8_basic`.

The I2C master implements the same protocol as
[chance189/I2C_Master](https://github.com/chance189/I2C_Master), written anew for this bus.

## License

MIT, see [LICENSE](LICENSE), except for the third-party code above.
