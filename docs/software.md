# Software

How firmware is built for this SoC and how a program fits into the memory map.
The boot sequence that gets a program to `main()` is in
[Boot and flash layout](boot-and-flash.md); the peripheral registers a program
talks to are in [Peripherals](peripherals.md).

## Layout of `fw/`

```
fw/sdk/        the reusable platform (everything an external project needs)
  core/          CPU header: rdcycle, the q-register and irq intrinsics, __RAMFUNC, IRQ_* helpers
  picorv_soc/    SoC definitions: register structs and base addresses (picorv_soc.h),
                 startup + IRQ stub (.S), vector table/dispatcher (irq_picorv_soc.c),
                 SystemInit, syscalls.c (_sbrk/_write for newlib), the linker script
  hal/           on-chip peripheral drivers: uart, seg7, and header-only gpio_in,
                 gpio_out, spi, i2c, delay, clock
  picorv-sdk.cmake            picorv_executable() / picorv_image()
  picorv-sdk-toolchain.cmake  the cross-compiler description
fw/devices/    drivers for external chips on a Pmod: st7789 (SPI display),
               sdspi + FatFs (SD card), mcp4725 (I2C DAC)
fw/boot/       the UART bootloader (own startup, own linker script)
fw/examples/   one directory per program
```

`fw/sdk/` stays usable with nothing plugged in; `fw/devices/` sits on top of it
and is linked only by the examples that use a chip. Dependencies point one way:
`sdk` <- `devices` <- `examples`.

## Memory sections

`fw/sdk/picorv_soc/linker/picorv_soc.ld` (the addresses must match `rtl/soc.v`;
the script `ASSERT`s the ones that matter):

| Section | Address (VMA) | Lives in flash at | Notes |
|---|---|---|---|
| `.isr_vector` | `0x20000000` (BRAM) | start of the app image | 32-word handler table, copied at reset |
| `.itcm` | `0x20000080` (BRAM) | right behind the table | IRQ entry stub first (`PROGADDR_IRQ`), then every `__RAMFUNC` |
| `.boot` | `0x08001000` (flash) | same | `Reset_Handler`; the app entry |
| `.text`, `.rodata` | flash window | same | execute/read **in place**, VMA = LMA |
| `.data` | `0x20001000` (BRAM) | after `.rodata` | copied at reset |
| `.bss` | BRAM above `.data` | none | zeroed at reset; a 1 KB IRQ stack follows it |
| stack | top of BRAM `0x20010000` | none | grows down |
| heap | `0x30000000`–`0x3000FFFF` | none | a separate 64 KB BRAM, only for `malloc` |

`KEEP()` is load-bearing on `.isr_vector`, `.itcm` and `.boot`: the build uses
`--gc-sections`, and the CPU reaches the reset handler and the IRQ stub by
address, not by symbol.

## Interrupts

picorv32 has **one hardware vector** (`PROGADDR_IRQ`), so dispatch is in
software:

- On entry the core provides `q0` = return address and `q1` = pending mask and
  saves nothing else. `_irq_stub` (`startup_picorv_soc.S`, in BRAM) saves the
  17 caller-saved words, switches to the dedicated 1 KB IRQ stack and calls
  `irq_dispatch()` (`irq_picorv_soc.c`), which walks the pending bits and calls
  through the table. There is **no nesting**.
- **Handlers are bound by name.** Every table entry is a weak
  `<Name>_IRQHandler`; defining a function of that name in your program
  overrides it. Names: `Timer`, `Ebreak`, `BusError`, `Switch`, `Button`,
  `BusFault`, then `IRQ6_IRQHandler`..`IRQ31_IRQHandler`. `IRQ_SetVector()`
  rebinds one at runtime.
- Mark a handler **`__RAMFUNC`** to place it in `.itcm`, so it runs from BRAM
  instead of behind a flash cache miss.
- Unmask a line with `IRQ_EnableIRQ(Timer_IRQn)`. The timer is a one-shot you
  re-arm with `Timer_Config(cycles)`.
- Defaults when a program defines nothing: the ordinary lines (`Timer`,
  `Switch`, `Button`, `IRQ6..31`) go to `Default_Handler`, which only counts in
  `irq_unhandled_count`. The three fault lines (`Ebreak`, `BusError`,
  `BusFault`) go to `Fault_Handler`, which prints a report over the UART (the
  IRQ number, the faulting PC and, for `BusFault`, the address and access kind)
  and then halts. The report is readable only once the program has set
  `UART->DIV`.
- The IRQ numbers and what drives them are in
  [Architecture](architecture.md#interrupts); the external ones are levels you
  clear by writing the block's `PEND` register.

## Writing a program

1. Create `fw/examples/<name>/` with a `main.c` and a `CMakeLists.txt`; copy
   `fw/examples/blink/CMakeLists.txt` (the standalone-or-nested boilerplate is
   already there) and rename. Every directory under `examples/` with a
   `CMakeLists.txt` is picked up automatically, so no other file changes.
2. In it:
   ```cmake
   picorv_executable(app_<name> SOURCES main.c LIBS picorv-sdk OUTPUT_NAME <name>)
   picorv_image(<name> "$<TARGET_FILE:app_<name>>" app_<name> byte)
   ```
   Add `picorv-devices` to `LIBS` for an external-chip driver, and `LIBC` to
   link newlib-nano (`malloc`, `printf`).
3. `#include "picorv_soc.h"` and use the register structs (`UART`, `GPIO`,
   `SPI`, ...) and the headers under `hal/`. Set `UART->DIV` before printing.
4. `make firmware`, then `make isp APP=<name>`. Each example keeps its own
   `build/fw/<name>.{elf,bin,hex,dis}`.

`main()` must not return. Code is fetched over SPI through an 8 KB cache, so the
first execution of any code path is slow; put anything latency-sensitive in
`__RAMFUNC`.

## Toolchain

- A bare-metal **rv32im / ilp32** GCC. The flags are fixed in
  `picorv-sdk-toolchain.cmake`: `-march=rv32im -mabi=ilp32 -Os -ffreestanding
  -fno-builtin -std=c11 -msmall-data-limit=0 -ffunction-sections
  -fdata-sections`, linked `-nostdlib --gc-sections -lgcc`. The core has no
  compressed ISA and no float unit, so a toolchain built for `rv32gc`/`ilp32d`
  produces code it cannot run.
- Found, in order, via the `PICORV_TOOLCHAIN` environment variable (its `bin`
  directory), `-DTOOLCHAIN_DIR=...`, or a `riscv64-unknown-elf-gcc` /
  `riscv32-unknown-elf-gcc` on `PATH`. Configure fails with a message if none
  is found. The development machine uses a from-source `riscv32-unknown-elf`
  GCC 16.1.0.
- **newlib-nano** is needed only by programs that pass `LIBC` (`heap`,
  `slideshow`, `audio_dac`). It must be built for the same rv32im/ilp32 target:
  ```
  git clone https://github.com/riscv-collab/riscv-gnu-toolchain
  cd riscv-gnu-toolchain
  ./configure --prefix=<anywhere> --with-arch=rv32im --with-abi=ilp32
  make -j$(nproc)
  ```
  then point `PICORV_NEWLIB_NANO` (or `-DNEWLIB_NANO_LIBDIR=`) at
  `<prefix>/riscv32-unknown-elf/lib`. The prebuilt multilib release tarballs do
  not work (hard-float, single target), and a vendor toolchain's `nano.specs`
  commonly ships without the `libc_nano.a` it names. There is deliberately no
  fallback to the toolchain's full newlib: its `memcmp()` hangs on a misaligned
  pointer, which this core traps instead of tolerating.
- Build outside `make` with:
  ```
  cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/picorv-sdk-toolchain.cmake
  cmake --build build/fw --target firmware
  ```
  The top `Makefile` runs exactly this, passing `APP` and `FLASH_OFFSET` through.
