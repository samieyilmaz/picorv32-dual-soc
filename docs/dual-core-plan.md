# Dual-core implementation plan

How [the dual-core design](dual-core-design.md) is built, one reviewable step at
a time. Each step leaves the tree working: every existing test still passes and
the single-core behaviour is unchanged unless the step says otherwise. Steps run
**in order**; each depends on the RTL of the one before.

Status: step 0 not started.

## Rules for every step

- **Regression before commit:** all eight sim targets (`make simcache simgpio
  simbusfault simseg7 simspi simgpioout simi2c simisp`) print `RESULT: PASS`,
  `python3 tools/isp.py --selftest` passes, `make ossbit` builds. A step that adds
  tests adds them to this list.
- **BRAM never exceeds 50 RAMB36** (check the yosys cell count in
  `build/oss/synth.log`).
- New source files are added to `sim/sim.mk`, `flow/oss/oss.mk` and
  `flow/vivado/build.tcl` alike.
- Comment style is the repository's: long "why" comments are intentional and are
  kept; only stale or wrong comments are fixed. No ARM/STM32 names; the on-chip
  memory is "BRAM".
- `fw/` keeps its CMake structure: each example standalone and nested through
  `add_subdirectory`.
- One commit per step, ending with the attribution line; never pushed.
- If a step cannot meet its acceptance criteria, it stops and reports instead of
  weakening a test.

## Step 0: split `soc.v` into tile + uncore (still one core)

- **Goal:** the structure the second core plugs into, with no behaviour change.
- **Tile** (new `rtl/tile.v`): picorv32, private RAM, heap, `flash_cache`,
  BUSFAULT, local address decode, a port to the uncore (a picorv32-style
  `valid/ready` bus) and a port from the cache to the flash controller.
- **Uncore** (what remains of `rtl/soc.v`): boot ROM, peripherals, `spimemio`,
  `SPICFG`, the read mux for shared slaves.
- **Acceptance:** regression passes; yosys cell counts (BRAM, DSP, FF) within a
  few percent of today's; nextpnr still meets 50 MHz.

## Step 1: memory budget and the second tile (held in reset)

- **Measure first:** for every example, `.data`+`.bss`+stack from the ELF and the
  heap it actually needs (from the code). Report the numbers.
- **Choose tile sizes** that fit 50 RAMB36 with both tiles, the mailbox RAM to
  come (2 blocks) and the boot ROM. Keeping core0 at today's 64 KB RAM + 64 KB heap
  does not fit (52 blocks), so at least one memory shrinks; RAM and heap sizes
  become tile parameters, core0 may be larger than core1. If an example does not
  fit the chosen sizes, stop and report rather than change the example.
- **Second tile:** instantiated with `resetn` held low by a fixed signal (the
  IPC block that drives it comes in step 2), its own cache.
- **Flash miss arbiter:** round robin between the two caches in front of
  `spimemio`.
- **Acceptance:** regression passes; a new sim check shows tile 1 makes no bus
  access while held; BRAM ≤ 50.

## Step 2: shared-slave arbiters and the IPC block

- **Generic 2:1 round-robin arbiter** (`rtl/arb2.v`) in front of every shared
  slave: each peripheral, the IPC block, (later) the mailbox RAM. A waiting
  master sees `mem_ready` low.
- **IPC block** (`rtl/ipc.v`) with the register map of the design document:
  `CORE_ID`, `LOCK[0..15]` + status/owner/error, two 32-word FIFOs + flags,
  doorbell, `CORE1_ENTRY`/`CORE1_RUN`/`C1_STATUS`, `IRQ_ROUTE`, `ACCESS` +
  `ACCESS_LOCK` (registers only; enforcement is step 4). IRQ 6 and 7 per core.
- `CORE1_RUN` now drives tile 1's reset; core0-only registers ignore core1 and
  record the write in core1's BUSFAULT.
- **New `sim/tb_ipc.v`:** two bus-functional masters: lock mutual exclusion under
  contention, FIFO empty/full/overflow/underflow and levels, IRQ levels, doorbell
  set/clear, the core0-only rule. Added to the regression as `make simipc`.

## Step 3: mailbox RAM, core1 start-up, first two-core program

- **Mailbox RAM** 8 KB at `0x60000000` behind an arbiter.
- **Boot ROM:** core1's reset vector is a stub that sets `C1_STATUS.started` and
  jumps to `CORE1_ENTRY`. Dual-port if the open-source flow infers it, otherwise an
  arbiter.
- **Firmware:** linker sections `.shared` / `.shared_bss`, their copy and zero
  loops in core0's `Reset_Handler`, a core1 start-up (`core1_entry`), the lower
  API layer in `fw/sdk/hal/ipc.h`, a minimal `ipc_setup` (start core1).
- **Example `fw/examples/dualcore/`** and a Verilator test (`make simdual`): core1
  starts, writes the shared RAM and sends a FIFO word; core0 checks both.

## Step 4: peripheral ownership

- **Access mask enforcement:** a core not allowed by `ACCESS[d]` gets an
  unmapped-style acknowledgement and a BUSFAULT record; `ACCESS_LOCK` freezes it.
- **IRQ routing** for the switch and button interrupts.
- **`gpio_out` SET/CLR/XOR** aliases.
- `ipc_setup` writes the ownership table and the lock bit before starting core1.
- **Tests:** forbidden access, writes after the lock, routing, SET/CLR/XOR.

## Step 5: upper API layer and documentation

- `mutex_t`, `semaphore_t`, `queue_t`, the message pool and the log ring, with the
  reserved lock and doorbell numbers, interrupt masking inside the SDK and
  timeouts.
- **Test:** both cores increment one mutex-protected counter 10,000 times each;
  exactly 20,000.
- **Docs:** the design moves from "proposal" to "implemented"; architecture,
  memory map, software and getting-started pages updated.

## Step 6: on the board

Not delegated: needs the Basys 3. A two-core slideshow (core0 reads the SD card,
core1 draws) and per-core cache hit/miss counters.
