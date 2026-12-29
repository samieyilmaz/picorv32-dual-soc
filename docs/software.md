# Software

How firmware is built for this SoC and how a program fits into the memory map.
The boot sequence that gets a program to `main()` is in
[Boot and flash layout](boot-and-flash.md); the peripheral registers a program
talks to are in [Peripherals](peripherals.md).

## Layout of `fw/`

```
fw/sdk/        the reusable platform (everything an external project needs)
  picorv_soc/    the SoC: register structs and base addresses
                 (picorv_soc.h), irq.h, system.h, syscalls.c (_sbrk/_write for newlib)
  picorv32/      the CPU: core_picorv32.h (rdcycle, the q-register and irq intrinsics,
                 __RAMFUNC, IRQ_* helpers), startup + IRQ stub (.S), vector
                 table/dispatcher (irq.c), SystemInit, the linker script
  hal/           on-chip peripheral drivers, one subdirectory each (hal/<name>/<name>.[ch]):
                 uart, seg7 (raw), gpio, spi, i2c, dma, delay, clock,
                 ipc (the dual-core API layers); headers declare, .c implements
  cmake/         picorv-sdk.cmake (picorv_executable() / picorv_image()) and
                 picorv-sdk-toolchain.cmake (the cross-compiler description)
  tools/         bin2hex.py (flash/ROM image converter)
fw/devices/    drivers for external chips on a Pmod, and the font for the board's
               own display: st7789 (SPI display), sdspi + FatFs (SD card),
               mcp4725 (I2C DAC), seg7 (7-segment font over hal/seg7)
fw/examples/   the example programs, one directory each
fw/boot/       the boot ROM image: the trampoline and core 1's stub (the ISP protocol
               itself is rtl/boot/bootfsm.v), own linker script, no C
fw/dualcore/   the two-core programs
fw/bench/      CoreMark and Dhrystone, with a build script of their own
```

`fw/sdk/` stays usable with nothing plugged in; `fw/devices/` sits on top of it
and is linked only by the examples that use a chip. Dependencies point one way:
`sdk` <- `devices` <- `examples`.

## Memory sections

`fw/sdk/picorv32/picorv_soc.ld` (the addresses must match `rtl/soc/soc.v`;
the script `ASSERT`s the ones that matter):

| Section | Address (VMA) | Lives in flash at | Notes |
|---|---|---|---|
| `.isr_vector` | `0x20000000` (BRAM) | start of the app image | 32-word handler table, copied at reset |
| `.itcm` | `0x20000080` (BRAM) | right behind the table | IRQ entry stub first (`PROGADDR_IRQ`), then every `__RAMFUNC` |
| `.boot` | `0x08001000` (flash) | same | `Reset_Handler`; the app entry |
| `.text`, `.rodata` | flash window | same | execute/read **in place**, VMA = LMA |
| `.data` | `0x20001000` (BRAM) | after `.rodata` | copied at reset |
| `.bss` | BRAM above `.data` | none | zeroed at reset; a 1 KB IRQ stack follows it |
| stack | top of BRAM `0x20008000` | none | grows down |
| heap | `0x30000000`–`0x30007FFF` | none | a separate 32 KB BRAM, only for `malloc` |
| `.shared` | `0x60000000` (mailbox RAM) | after `.data`'s image | `__SHARED` variables: copied **by core0 only** |
| `.shared_bss` | mailbox RAM above `.shared` | none | `__SHARED_BSS` variables: zeroed by core0 only; must stay below `0x60001000`, where the IPC layer's own region begins (`picorv_soc.ld` asserts it) |

`KEEP()` is load-bearing on `.isr_vector`, `.itcm` and `.boot`: the build uses
`--gc-sections`, and the CPU reaches the reset handler and the IRQ stub by
address, not by symbol.

## Interrupts

picorv32 has **one hardware vector** (`PROGADDR_IRQ`), so dispatch is in
software:

- On entry the core provides `q0` = return address and `q1` = pending mask and
  saves nothing else. `_irq_stub` (`startup.S`, in BRAM) saves the
  17 caller-saved words, switches to the dedicated 1 KB IRQ stack and calls
  `irq_dispatch()` (`irq.c`), which walks the pending bits and calls
  through the table. There is **no nesting**.
- **Handlers are bound by name.** Every table entry is a weak
  `<Name>_IRQHandler`; defining a function of that name in your program
  overrides it. Names: `Timer`, `Ebreak`, `BusError`, `Switch`, `Button`,
  `BusFault`, then `IRQ6_IRQHandler`..`IRQ31_IRQHandler`. `IRQ_SetVector()`
  rebinds one at runtime.
- Mark a handler **`__RAMFUNC`** to place it in `.itcm`, so it runs from BRAM
  instead of behind a flash cache miss.
- Unmask a line with `IRQ_EnableIRQ(Timer_IRQn)`; `IRQ_EnableFaults()` unmasks
  the three fault lines at once. The timer is a one-shot you
  re-arm with `Timer_Config(cycles)`. IRQ 6 is the IPC FIFO and IRQ 7 the
  IPC doorbell; the switch/button routes (IRQ 3/4) are per core and set in
  `ipc_setup()`'s table (see [The two cores](#the-two-cores)).
- Defaults when a program defines nothing: the ordinary lines (`Timer`,
  `Switch`, `Button`, `IRQ6..31`) go to `Default_Handler`, which only counts in
  `irq_unhandled_count`. The three fault lines (`Ebreak`, `BusError`,
  `BusFault`) go to `Fault_Handler`, which prints a report over the UART (the
  IRQ number, the faulting PC and, for `BusFault`, the address and access kind)
  and then halts. The report is readable only once the program has called
  `uart_init()`.
- The IRQ numbers and what drives them are in
  [Architecture](architecture.md#interrupts); the external ones are levels you
  clear by writing the block's `PEND` register.

## The two cores

Since the dual-core work the SoC is two identical CPU tiles running one
firmware image; `fw/sdk/hal/ipc/ipc.h` carries both API layers for them, and
[Dual-core design](dual-core-design.md) is the full picture. What a program
needs to know:

**Every ordinary global exists once per core.** The same address means each
core's own BRAM: a plain `static int x;` in shared code is two independent
variables. Anything the cores are to share goes in the mailbox RAM explicitly:

```c
__SHARED     int mode = 3;   // .shared: initial value copied from flash by core0
__SHARED_BSS int result;     // .shared_bss: zeroed by core0
```

One writer wherever possible: write the data, `ipc_barrier()`, then the flag
(or FIFO word / doorbell bit) that publishes it. Two writers take a
`mutex_t`; a one-way stream of blocks is the message pool; core1's console is
the log ring. "Which tool for which case" is table 1 of
[Dual-core design](dual-core-design.md#synchronisation). Object state lives in
`__SHARED_BSS` variables the caller declares, so there is no allocation and no
limit beyond the 4 KB mailbox half the linker section owns.

**Starting core1 is core0's job, from `main()`:**

```c
static const io_owner_t owners[] = {
    { DEV_SPI, CORE1 }, { DEV_JA_GPIO, CORE1 }, { DEV_LED, SHARED },
};

if (ipc_setup(owners, 3, core1_main) != IPC_OK) { ... }
static void core1_main(void) { ... for (;;) ...; }
```

`ipc_setup()` writes the peripheral ownership table (anything it does not name
stays core0's, as after reset — so single-core programs are unaffected),
freezes it, and releases core1 on `core1_main()`, which runs with its own
stack and its own fresh copy of every non-shared global and must not return.
`core1_start(fn)` starts or restarts core1 without touching the (locked)
table. The message pool and log ring get their one-time setup
(`msg_pool_setup()`, `ring_init()`) before that same call.

**The two API layers** (`fw/sdk/hal/ipc/ipc.h`, both declared in the one header, implemented in `ipc.c`): the upper one —
`mutex_t`, `semaphore_t`, `queue_t`, the message pool, the log ring — for
ordinary code, with cycle timeouts and `IPC_*` status returns; the lower one —
`lock_try`/`lock_release`, `fifo_send`/`fifo_recv`, `db_ring`/`db_pending`/
`db_clear` — for code that wants the registers' raw timing. Numbers are
reserved so the two cannot collide: hardware locks 0..3 and doorbell bit 0
are the SDK's, the user's raw locks start at `lock_claim_unused()` (LOCK[4] up)
and its doorbell bits at bit 1.

**Interrupt handlers follow stricter rules.** Only calls that never sleep are
legal in a handler: `sem_post`, `mutex_try_lock`, `queue_try_push`/`try_pop`,
the `msg_*` calls, `ring_put`/`ipc_log`. The waiting calls (`mutex_lock`,
`sem_wait`, `queue_push`/`queue_pop`) sleep with `__WFI()` and are not.
Handlers on core1 use the reserved doorbell bit (bit 0) only to be woken by,
never to wake with — `db_ring()` reaches the other core. And the timer: a
waiting call arms the core's own one-shot timer as its timeout alarm, so a
program does not arm or unmask `Timer_IRQn` across one (see
[Dual-core design](dual-core-design.md#user-api) for the exact rule).

**Core1 has no UART** — the UART (and after reset every other peripheral) is
core0's. Core1 logs with `ipc_log()` into the mailbox RAM ring that core0
drains to the UART with `ipc_log_drain()`.

## Writing a program

1. Create `fw/examples/<name>/` with a `main.c` and a `CMakeLists.txt`; copy
   `fw/examples/blink/CMakeLists.txt` (the standalone-or-nested boilerplate is
   already there) and rename. Add `add_subdirectory(<name>)` and the
   `<name>_image` target to `fw/examples/CMakeLists.txt`; no other file changes.
2. In it:
   ```cmake
   picorv_executable(app_<name> SOURCES main.c LIBS picorv-sdk OUTPUT_NAME <name>)
   picorv_image(<name> "$<TARGET_FILE:app_<name>>" app_<name> byte)
   ```
   Add `picorv-devices` to `LIBS` for an external-chip driver, and `LIBC` to
   link newlib-nano (`malloc`, `printf`).
3. `#include "picorv_soc/picorv_soc.h"` and use the register structs (`UART`, `LED`,
   `SPI`, ...) and the headers under `hal/`. Call `uart_init()` before printing.
4. `make firmware`, then `make isp APP=<name>`. Each example keeps its own
   `build/fw/<name>.{elf,bin,hex,dis}`.

`main()` must not return. Code is fetched over SPI through an 8 KB cache, so the
first execution of any code path is slow; put anything latency-sensitive in
`__RAMFUNC`. (For a two-core program, that includes the interrupt handlers that
feed the other core — see [The two cores](#the-two-cores) above.)

## Toolchain

- A bare-metal **rv32im / ilp32** GCC. The flags are fixed in
  `fw/sdk/cmake/picorv-sdk-toolchain.cmake`: `-march=rv32im -mabi=ilp32 -Os -ffreestanding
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
  cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/cmake/picorv-sdk-toolchain.cmake
  cmake --build build/fw --target firmware
  ```
  The top `Makefile` runs exactly this, passing `APP` and `FLASH_OFFSET` through.
