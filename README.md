# PicoRV32 QSPI Execute-in-Place — Digilent Basys 3

A bare-metal PicoRV32 RISC-V soft-core that boots from the Basys 3's onboard
Quad-SPI flash and executes `.text`/`.rodata` in place out of that flash for
the program's entire life, through a read-only cache.

The reset vector points into a small boot ROM baked into the bitstream. That
hardware bootloader (rtl/bootfsm.v) gives a PC on the USB-UART 2 s to
reprogram the app (see
[In-system programming](docs/in-system-programming.md)), then jumps into the
memory-mapped flash window, so the app's instructions are fetched over SPI. The
app's assembly startup copies `.data` into BRAM, zeroes `.bss`, and jumps to
`main()` — which keeps running out of the flash window, same as `.boot` did,
with every fetch going through `flash_cache` first. The flash is read continuously for the rest of the run,
not just at boot; it is never *written*.

## What it has to do

The original specification laid out five requirements. All five are verified
(see [Verification status](docs/verification.md)), four in simulation and all five on hardware.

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
   cache is still empty (see [In-system programming](docs/in-system-programming.md)).
   This is a conscious trade in exchange for a far smaller block-RAM
   footprint than the original 128 KB BRAM design (32 → 20 RAMB36E1 with the
   boot ROM; the two-core design later built on it is at 38 of 50 — see
   [Verification status](docs/verification.md)), not a
   regression against the original spec.

## Quick start

```
make firmware       # every fw/examples/<name> program + the trampoline ROM image
make ossbit         # bitstream with open-source tools  -> build/top_oss.bit
make ossprogram     # load it over JTAG (volatile)      (or: make ossflash)
make isp APP=blink  # upload an app over UART; press btnC when prompted
make simisp         # end-to-end test (plus simcache, simgpio, simi2c, simdual, ...)
```

With Vivado instead of the open-source tools: `make bit mcs program`. The
full target list is in [Build and program](docs/build.md); starting from a
blank machine, follow [Getting started](docs/getting-started.md).

## Documentation

| Page | What is in it |
|---|---|
| [Getting started](docs/getting-started.md) | from a fresh machine and a Basys 3 to a running app, step by step |
| [Architecture](docs/architecture.md) | block diagram, modules, bus protocol, clock and reset, CPU configuration, interrupts |
| [Boot and flash layout](docs/boot-and-flash.md) | power-on sequence, what `Reset_Handler` does, where everything sits in the flash |
| [Software](docs/software.md) | `fw/` layout, linker sections, interrupt handling, writing a program, toolchain |
| [Memory map](docs/memory-map.md) | CPU address map, the NULL guard band, the flash window |
| [Peripherals](docs/peripherals.md) | UART, GPIO, SPI, I2C, display, SD card/FatFs, heap BRAM, bus fault recorder |
| [Flash cache](docs/flash-cache.md) | the read-only 4-way cache in front of `spimemio` |
| [Build and program](docs/build.md) | make targets, the Vivado and open-source flows, flashing |
| [Open-source flow](docs/open-source-flow.md) | yosys + nextpnr + prjxray: tool setup, versions, bitstream compression, limits |
| [In-system programming](docs/in-system-programming.md) | the UART bootloader and its wire protocol |
| [Verification status](docs/verification.md) | what is tested in simulation and what on hardware |
| [Limitations](docs/limitations.md) | two things this design does not do |
| [Bring-up notes](docs/bring-up.md) | board-level gotchas found along the way |
| [DMA engine](docs/dma-design.md) | four-channel general-purpose DMA between memory and the SPI FIFOs, its bus, authority and rules — implemented, tested in simulation |
| [Dual-core design](docs/dual-core-design.md) | two identical tiles, IPC, peripheral ownership, the mutex/semaphore/queue layer — implemented, tested in simulation |
| [Dual-core plan](docs/dual-core-plan.md) | the implementation steps and their acceptance criteria |
| [Hardware bootloader](docs/boot-fsm-design.md) | **as built, the only bootloader**: `rtl/bootfsm.v` owns the whole ISP boot with the tiles held until it decides, the trampoline ROM (`fw/boot/trampoline.S`), BOOTSTS — verified in sim (42/42 + the mutation matrix) and on the board; the C bootloader is deleted |

## Documentation site

The pages above also build into a browsable site, in English and Turkish, with
block diagrams that follow the light/dark theme:

```
make docs          # build/site/ (the tools install into build/docs-venv on first use)
make docs-serve    # live preview on http://127.0.0.1:8000
```

The diagrams are generated by `tools/docs/diagrams.py` into
`docs/assets/diagrams/`; edit the script, not the SVGs. Turkish pages are
`docs/<name>.tr.md`; a page without one shows the English text.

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

## Layout

```
build/             ALL generated output: firmware, simulation, bitstream, mcs
board/basys3/top.v      Basys 3 top: MMCME2_BASE, reset, STARTUPE2, QSPI IOBUFs, pin ports
board/basys3/basys3.xdc pins + configuration properties
rtl/soc.v        uncore: boot ROM, peripherals, IPC block, flash controller, shared-slave decode + arbiters
rtl/tile.v       CPU tile: picorv32, main + heap BRAM, flash cache, BUSFAULT, local decode
rtl/bram.v       byte-write-enabled block RAM, instantiated twice per tile:
                 the main one (32 KB, .data/.bss/stack) and the heap (32 KB)
rtl/arb_flash.v  round-robin arbiter between the two tiles' cache misses
rtl/arb2.v       2:1 round-robin arbiter, one in front of every shared slave
rtl/arb3.v       3:1 round-robin arbiter (arb2 plus the DMA engine), in front of the SPI blocks and the mailbox RAM
rtl/dma.v        DMA engine: four channels, one bus port, paced by the SPI FIFOs
rtl/ipc.v        IPC block: CORE_ID, hardware locks, FIFOs, doorbell, core1 run
                 control, IRQ_ROUTE + ACCESS (peripheral ownership)
rtl/bootrom.v    8 KB read-only boot ROM, initialised with the trampoline + core1 stub
rtl/flash_cache.v  8 KB, 4-way set-associative read-only cache, flash window
rtl/gpio_in.v    debounced, edge-interruptible input block (SWITCH, BUTTON)
rtl/busfault.v   latches the first unmapped bus access, raises IRQ 5 (BUSFAULT)
rtl/seg7.v       4-digit 7-segment scanner: raw segment byte per digit, hardware scan
rtl/spi_master.v SPI master, Pmod JA + JB (2 instances): DIV/CTRL/DATA, IDLE->SHIFT->DONE shift engine
rtl/gpio_out.v   GPIO output block with SET/CLR/XOR aliases (LED, JA_GPIO):
                 one write changes bits without a read-modify-write race
                 between the cores
rtl/i2c_master.v I2C master, Pmod JB top row: DIV/CTRL/DATA, open-drain START/STOP/byte state machine
rtl/vendor/      picorv32.v, spimemio.v, simpleuart.v  (unmodified upstream)
sim/tb_flash_cache.v  standalone flash_cache unit testbench (make simcache)
sim/tb_arb_flash.v  standalone flash miss arbiter testbench, two caches (make simarb)
sim/tb_gpio_in.v standalone gpio_in unit testbench (make simgpio)
sim/tb_busfault.v standalone busfault unit testbench (make simbusfault)
sim/tb_seg7.v    standalone seg7 unit testbench (make simseg7)
sim/tb_spi_master.v  standalone spi_master unit testbench (make simspi)
sim/tb_spi_stress.v  randomised stress of spi_master's RX burst path (make simspi)
sim/tb_gpio_out.v  standalone gpio_out unit testbench (make simgpioout)
sim/tb_i2c_master.v  standalone i2c_master unit testbench (make simi2c)
sim/tb_ipc.v     IPC block + arb2 testbench, two bus-functional masters (make simipc)
sim/tb_arb3.v    standalone 3-master arbiter testbench (make simarb3)
sim/tb_dma.v     standalone DMA engine testbench against a mock bus (make simdma)
sim/tb_dual.v    both cores on the real SoC, five two-core firmware images (make simdual)
sim/spiflash_rw.v  writable single-lane flash model (erase/program)
sim/sdcard_model.v  behavioral SPI-mode SD card (reads), SPI1 of make simdual's mode 4
sim/tb_isp.v     end-to-end UART programming testbench (make simisp)
sim/host/        host-side stand-ins for the SDK headers (hal/{clock,delay,dma,
                 spi,uart}/ and picorv_soc/): make simsd compiles the real
                 fw/devices/sdspi/sdspi.c against them on the PC,
                 sim/sdspi_host_test.c being that test (see docs/dma-design.md)
fw/sdk/core/core_picorv32.h
                 CPU layer: custom IRQ instructions, IRQ_EnableIRQ,
                 IRQ_SetVector, Timer_Config, __RAMFUNC
fw/sdk/picorv_soc/picorv_soc.h
                 device header: IRQn_Type, UART/GPIO/SPI/SPI1/JA_GPIO/I2C/SPIMEM
                 registers, JA (SPI+JA_GPIO bundled as one handle)
fw/sdk/picorv_soc/startup/startup.S
                 Reset_Handler (header + .data copy, .bss zero, SystemInit,
                 main) and the IRQ entry stub at PROGADDR_IRQ
fw/sdk/picorv_soc/irq/irq.[ch]
                 vector table, weak *_IRQHandler defaults (declared in the .h), dispatcher
fw/sdk/picorv_soc/system/system.[ch]
                 SystemInit, SystemCoreClock
fw/sdk/picorv_soc/syscalls/syscalls.c
                 newlib _sbrk()/_write() stubs, opt-in via LIBC (see [Heap BRAM](docs/peripherals.md#heap-bram))
fw/sdk/picorv_soc/linker/picorv_soc.ld
                 IRQ header in BRAM, .boot at APP_ENTRY_ADDR, XIP
                 .text/.rodata, .data AT> FLASH (copied), IRQ stack,
                 HEAP region (_heap_start/_heap_end)
fw/sdk/hal/uart/uart.[ch]     UART output helpers
fw/sdk/hal/gpio_in/gpio_in.[ch]     driver for the SWITCH/BUTTON blocks
fw/sdk/hal/seg7/seg7.[ch]     7-segment scanner driver: raw segment bytes
fw/sdk/hal/spi/spi.[ch]         SPI master driver: init/CS/transfer/burst path,
                 takes an SPI_TypeDef* (JA.spi or SPI1) per call
fw/sdk/hal/gpio_out/gpio_out.[ch]    driver for JA.gpio: gpio_pin_t
                 handle + set/clear/write, same split as gpio_in.h
fw/sdk/hal/i2c/i2c.[ch]         I2C master driver: init/start/stop/write/read,
                 takes the I2C_TypeDef* (there is only one)
fw/sdk/hal/delay/delay.[ch]       cycle-counter delay_ms()/deadline_t
fw/sdk/hal/dma/dma.[ch]         DMA driver: channel start/wait/abort, wait-by-sleep
                  on the finish IRQ
fw/sdk/hal/ipc/ipc.[ch]         the dual-core API: ipc_setup/core1_start and the lower
                 register wrappers; on top of them mutex_t/semaphore_t/queue_t,
                 the message pool and the log ring
fw/devices/seg7/seg7_display.[ch]  7-segment font on top of hal/seg7: hex, decimal, custom symbols
fw/devices/mcp4725/mcp4725.[ch]  MCP4725 12-bit I2C DAC driver: Fast Mode
                 Write, built on hal/i2c
fw/devices/st7789/st7789.[ch]  ST7789 240x240 SPI display driver (+ st7789_font8x8.h)
fw/devices/sdspi/sdspi.[ch]  SD/SDHC/SDXC-over-SPI block driver, hardwired to SPI1 (Pmod JB)
fw/devices/sdspi/ffconf.h  FatFs config for this board (3 changes from stock)
fw/devices/sdspi/diskio.c  FatFs<->sdspi.h disk I/O glue
fw/devices/vendor/fatfs/  FatFs R0.16 (elm-chan.org), unmodified: ff.[ch], diskio.h
fw/boot/         the trampoline boot ROM image (the ISP protocol itself is
                 rtl/bootfsm.v's): trampoline + core1 stub, ~40 words, no C
fw/examples/blink/     default program: timer-IRQ LED walk
fw/examples/switches/  switch->LED mirror + button demo (make isp APP=switches)
fw/examples/seg7/      0..9999 decimal counter on the 7-segment display
fw/examples/muldiv/    RV32M bring-up check: MUL/MULH/DIV/REM over UART (make isp APP=muldiv)
fw/examples/heap/      malloc()/free() + printf() against the heap BRAM (make isp APP=heap)
fw/examples/st7789/    full-speed screen redraw demo, Pmod JA (make isp APP=st7789)
fw/examples/slideshow/  img0.raw..img9.raw from SD card (FatFs) to ST7789 by DMA, one core, 39 ms a frame (make isp APP=slideshow)
fw/examples/audio_dac/  SD-card-streamed audio to the MCP4725 DAC, I2C fast mode 400 kHz (make isp APP=audio_dac)
fw/examples/dualcore/   the two-core programs: the first two-core program, core1
                 stopped mid-transfer, peripheral ownership, the mutex/
                 semaphore/queue/message-pool/log-ring test, and the DMA engine
                 on both cores (make simdual)
flow/vivado/           Vivado batch scripts: build, mcs, program
flow/oss/              open-source bitstream flow (oss.mk, xc7compress.py)
tools/isp.py           PC upload tool for the bootloader (make isp)
tools/isp.mk           make glue for it (isp/ispclear/ispwipe)
docs/                  the pages indexed above
```

**Adding a program.** Create `fw/examples/<name>/` and include `picorv_soc.h`
(and `hal/uart/uart.h`/`hal/gpio_in/gpio_in.h`/`seg7_display.h` if needed), plus a `CMakeLists.txt` that
builds `app_<name>` -- copy one from an existing example. Add an
`add_subdirectory(<name>)` and the `<name>_image` target to
`fw/examples/CMakeLists.txt`; `fw/CMakeLists.txt` needs no change.
`APP=<name>` (default `blink`) then names the
one `make isp` uploads (each example keeps its own
`<name>.elf/.bin/.hex/.dis`). Interrupts bind by name: define
`Timer_IRQHandler` (or `Ebreak_IRQHandler`, `BusError_IRQHandler`,
`Switch_IRQHandler`, `Button_IRQHandler`, `BusFault_IRQHandler`,
`IRQ6_IRQHandler`..`IRQ31_IRQHandler`)
to override the weak default, mark it `__RAMFUNC` to run it from BRAM, and
unmask the line with `IRQ_EnableIRQ()`.

`rtl/vendor/` and `sim/vendor/` are unmodified files from
[YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) (ISC licensed).
