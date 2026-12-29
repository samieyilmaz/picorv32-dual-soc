# Dual-core implementation plan

How [the dual-core design](dual-core-design.md) is built, one reviewable step at
a time. Each step leaves the tree working: every existing test still passes and
the single-core behaviour is unchanged unless the step says otherwise. Steps run
**in order**; each depends on the RTL of the one before.

This page is the record of that work. The build and Fmax figures in it come from
the open-source flow (yosys, nextpnr; `make ossbit`, `build/oss/`) the project
used then; it has since been replaced by Vivado ([Build and program](build.md))
and is in the git history (`flow/oss/`).

Status: step 0 done (`rtl/soc/soc.v` split into `rtl/soc/tile.v` + uncore); step 1 done
(heap 16 KB per tile, second tile held in reset, `rtl/bus/arb_flash.v`, 46 RAMB36 + 2
reserved); step 2 done (`rtl/bus/arb2.v` in front of every shared slave, `rtl/soc/ipc.v`,
`CORE1_RUN` drives tile 1's reset, IRQ 6/7 per core, still 46 RAMB36; no
firmware writes `CORE1_RUN` until step 3's boot stub); step 3 done (mailbox RAM at
`0x60000000` behind its own arbiter, core 1's stub at `0x1FFF1F00` in a now
dual-ported boot ROM, `.shared`/`.shared_bss`, `core1_entry`, the lower API layer in
`fw/sdk/hal/ipc/ipc.h`, `fw/dualcore/`, `make simdual`, and the stop-mid-transfer
fix: `CORE1_RUN <- 0` waits until core 1 has no unfinished shared-slave access;
48 RAMB36, Fmax 63.2 MHz); step 4 done (access mask enforced in the uncore: a refused access is acked
unmapped-style and recorded in that core's BUSFAULT, decision from registers
only, revocation takes effect on core 1's next access; `IRQ_ROUTE` wired;
`gpio` OUT_SET/OUT_CLR/OUT_XOR; `ipc_setup(owners, n, fn)` replaces
core1_start's path; 48 RAMB36, Fmax 65.5 MHz); **step 5 done** (the upper API
layer in `fw/sdk/hal/ipc/ipc.h`: `mutex_t`/`semaphore_t`/`queue_t` under four
reserved locks, the message pool and log ring in the mailbox RAM's upper half,
timeouts in cycles with the core's own timer as the alarm, `lock_claim_unused()`;
the 20,000 mutex counter in `dualcore_sync` under `make simdual`'s fourth mode,
mutation-checked; `docs/` moved from proposal to as-built; no RTL change, 48
RAMB36, Fmax 69.9 MHz). Afterwards the per-tile memories were resized (RAM 64 KB -> 32 KB, heap 16 KB -> 32 KB,
bootloader's borrowed region now `0x20007000`; 40 of 50 RAMB36, 10 spare). Step 6 (on the board) is partly done: the 40-block bitstream
configures from the flash, the single-core examples that need no extra hardware
(`blink`, `seg7`, `switches`, `muldiv`, `heap`), the display example `st7789`,
the SD-card example `slideshow` and both two-core test images (`dualcore`,
`dualcore_sync`) and the two-core slideshow `dualslide` (removed later) pass on a Basys 3
(158 ms per frame from the UART); per-core cache
counters and a re-run of `dualcore_sync` after the doorbell-wake fix remain.

## Rules for every step

- **Regression before commit:** all eleven sim targets (`make simcache simarb
  simgpio simbusfault simseg7 simspi simi2c simisp simipc simdual`) print
  `RESULT: PASS`, `python3 tools/isp.py --selftest` passes, `make ossbit` builds. A step
  that adds tests adds them to this list. (`simarb`, step 1: the flash miss
  arbiter with two caches; `simisp` also checks, since step 1, that tile 1 makes
  no bus access while held in reset, and since step 2 that no shared-slave
  arbiter serves it; `simipc`, step 2: the IPC block and `rtl/bus/arb2.v` with two
  bus-functional masters; `simdual`, step 3: both cores on the real SoC running the
  `dualcore`, `dualcore_stop`, and since step 4 the `dualcore_own` and since
  step 5 the `dualcore_sync` images.) Also `make firmware`, and from step 3 the
  Fmax from `build/oss/pnr.log` stays at or above 55 MHz.
- **BRAM never exceeds 50 RAMB36** (check the yosys cell count in
  `build/oss/synth.log`).
- New source files are added to `sim/sim.mk`, `flow/oss/oss.mk` and
  `flow/vivado/build.tcl` alike.
- Comment style is the repository's: long "why" comments are intentional and are
  kept; only stale or wrong comments are fixed. No borrowed vendor architecture
  names; the on-chip memory is "BRAM".
- `fw/` keeps its CMake structure: each example standalone and nested through
  `add_subdirectory`.
- One commit per step.
- If a step cannot meet its acceptance criteria, it stops and reports instead of
  weakening a test.

## Step 0: split `soc.v` into tile + uncore (still one core)

- **Goal:** the structure the second core plugs into, with no behaviour change.
- **Tile** (new `rtl/soc/tile.v`): picorv32, private RAM, heap, `flash_cache`,
  BUSFAULT, local address decode, a port to the uncore (a picorv32-style
  `valid/ready` bus) and a port from the cache to the flash controller.
- **Uncore** (what remains of `rtl/soc/soc.v`): boot ROM, peripherals, `spimemio`,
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

- **Generic 2:1 round-robin arbiter** (`rtl/bus/arb2.v`) in front of every shared
  slave: each peripheral, the IPC block, (later) the mailbox RAM. A waiting
  master sees `mem_ready` low.
- **IPC block** (`rtl/soc/ipc.v`) with the register map of the design document:
  `CORE_ID`, `LOCK[0..15]` + status/owner/error, two 32-word FIFOs + flags,
  doorbell, `CORE1_ENTRY`/`CORE1_RUN`/`C1_STATUS`, `IRQ_ROUTE`, `ACCESS` +
  `ACCESS_LOCK` (registers only; enforcement is step 4). IRQ 6 and 7 per core.
- `CORE1_RUN` now drives tile 1's reset; core0-only registers ignore core1 and
  record the write in core1's BUSFAULT.
- **New `sim/soc/tb_ipc.v`:** two bus-functional masters: lock mutual exclusion under
  contention, FIFO empty/full/overflow/underflow and levels, IRQ levels, doorbell
  set/clear, the core0-only rule. Added to the regression as `make simipc`.

## Step 3: mailbox RAM, core1 start-up, first two-core program

- **Mailbox RAM** 8 KB at `0x60000000` behind an arbiter.
- **Boot ROM:** core1's reset vector is a stub that sets `C1_STATUS.started` and
  jumps to `CORE1_ENTRY`. Dual-port if the open-source flow infers it, otherwise an
  arbiter. (Done: yosys maps the two read ports onto the same 2 RAMB36 in true
  dual-port mode and nextpnr places it; the stub is 20 bytes at `0x1FFF1F00`, the last
  256 bytes of the ROM, the bootloader below it is 2,748 bytes of the remaining
  7.75 KB.)
- **Firmware:** linker sections `.shared` / `.shared_bss`, their copy and zero
  loops in core0's `Reset_Handler`, a core1 start-up (`core1_entry`), the lower
  API layer in `fw/sdk/hal/ipc/ipc.h`, a minimal start (`core1_start(fn)`; the
  ownership-table `ipc_setup` is step 4). `core1_start` sets `CORE1_ENTRY` to
  `core1_entry` and passes `fn` in `ipc_core1_fn`, one `.shared_bss` word that
  `core1_entry` reads, so no FIFO protocol is needed.
- **Example `fw/dualcore/`** and a Verilator test (`make simdual`): core1
  starts, writes the shared RAM and sends a FIFO word; core0 checks both.
- **Stopping core1 mid-transfer** (from step 2's known issue): `CORE1_RUN <- 0` takes
  effect only once no shared arbiter is serving core1 an unfinished transaction
  (`CORE1_RUN` bit 1, STOPPING, reads 1 meanwhile; core1 finishes the access in
  flight but starts no new one). Tested in `tb_ipc` (7b) and on the SoC by the
  `dualcore_stop` image (`simdual`).

## Step 4: peripheral ownership

- **Access mask enforcement:** a core not allowed by `ACCESS[d]` gets an
  unmapped-style acknowledgement and a BUSFAULT record; `ACCESS_LOCK` freezes it.
  (Done in `rtl/soc/soc.v`, "Peripheral ownership": the access never reaches the
  slave's arbiter, and a transaction core 1 already has in flight is let finish,
  the same rule as the stop handshake.)
- **IRQ routing** for the switch and button interrupts.
- **`gpio` SET/CLR/XOR** aliases (`+0x4/+0x8/+0xC` of the LED and JA GPIO blocks).
- `ipc_setup` writes the ownership table and the lock bit before starting core1.
  (`core1_start` stays for restarting core 1 with the table as locked; both share
  `ipc_core1_launch`.)
- **Tests:** forbidden access, writes after the lock, routing, SET/CLR/XOR.
  (`tb_ipc` test 9: the aliases through an arbiter; `simdual` mode 0: core 1 uses
  the peripheral it was given and is refused another; mode 2, the `dualcore_own`
  image: the refusals counted per tile, the lock, all 16 `IRQ_ROUTE` values on the
  interrupt lines, both cores XOR-ing different LED bits in the same cycle.)

## Step 5: upper API layer and documentation

- (Done.) `mutex_t`, `semaphore_t`, `queue_t`, the message pool and the log
  ring in `fw/sdk/hal/ipc/ipc.h` (+ `ipc.c`). Four reserved hardware locks, one
  per object kind (mutex 0, semaphore 1, queue 2, message pool 3), doorbell
  bit 0 (`IPC_EV_SYNC`) as the wake-up, `lock_claim_unused()` for the user's
  raw locks. Every reserved-lock hold masks the holding core's interrupts and
  restores them after; every waiting call takes a cycle timeout, sleeps with
  `__WFI()`, and arms the core's own one-shot timer as the timeout alarm (the
  one rule: a program does not arm or unmask the timer across a waiting
  call). The message pool's blocks and the log ring live at fixed addresses
  in the mailbox RAM's upper half, which the linker script now protects.
- **Test:** `dualcore_sync`, the fourth `make simdual` image: both cores
  increment one mutex-protected counter 10,000 times each and the testbench
  reads exactly 20,000 out of the mailbox RAM; mutation-checked (with the
  mutex's internal lock skipped it reads 77). The same image covers the owner
  errors (`IPC_ERR_RECURSE`, `IPC_ERR_NOT_OWNER`), a sleeping `mutex_lock`
  woken by the unlock's doorbell ring, the semaphore and queue fed from
  core1's timer interrupt, the message pool (exhaustion, the empty-FIFO
  `msg_recv() == NULL`, a three-block transfer checked both ways) and the log
  ring (512 known characters drained while core1 writes, then
  `ipc_log_drain()`).
- **Docs:** the design moved from "proposal" to as-built (the reserved
  numbers, the mailbox's SDK half, the timer-as-alarm rule, the as-built BRAM
  budget and open items); architecture, memory map, peripherals, software,
  getting-started and the README updated.

## Step 6: on the board

Needs the Basys 3. **Done:** bitstream written to the flash and
configured from it, the five hardware-free single-core examples, and
`dualcore` / `dualcore_sync` (both `0x600D` on the LEDs), `st7789` with a
display on Pmod JA, `slideshow` with an SD card on Pmod JB, and the two-core
slideshow `fw/examples/dualslide/` (removed later; core0 reads the SD card, core1 draws: the
images appear, 158 ms per frame over 21 frames, no error line; it also passes in
simulation, `make simdual` mode 4 of the time, mutation-checked). **Open:** per-core cache hit/miss counters. (`dualcore_sync` was re-run on the board after
the doorbell-wake fix, and `dualcore_stop`, `dualcore_own` and `dualcore_dma` were run
too: all 0x600D.) The single-core `slideshow` (the CPU-path version of the time, since replaced by the
card-to-display DMA one) now
prints its frame time too: 253 ms, against `dualslide`'s 158 ms (1.60 times
faster. The profiling image `dualslide_prof` shows that the SD side limits the
pipeline (155.1 ms of `f_read` per frame against 127.1 ms of drawing, core 1
idle 29.2 ms), and that about 34 ms of it is the 0.3 ms every 1 KB `f_read`
costs on top of the byte loop; see the design doc. A firmware-only byte-loop
cleanup (no RTL) then took it to 132 ms (7.6 frames a second, 1.92 times the
single-core 253 ms): `read` 128.9 ms, `draw` 78.4 ms, core 1 idle 51.4 ms, images
unchanged; then keeping the SD multi-block read open between sequential calls
(firmware only, host-tested with a mock card) reached **97 ms** (10.3 frames a
second, 2.6 times the single-core 253 ms): `read` 94.2 ms, `draw` 78.5 ms.
The first change to the hardware, a FIFO/burst path in the SPI masters
(`TXW`/`RXN`/`RXW`, [Peripherals](peripherals.md)), then reached **48 ms** (20.8
frames a second, 5.3 times the single-core 253 ms; the single-core `slideshow`
itself fell from 253 to 85 ms): `read` 42.2 ms, `draw` 45.3 ms, core 1 waiting
1.5 ms, images unchanged and the display showing them correctly. Its first
board run hung every SD block read and found two bugs the simulations had
missed (the RX engine did not stop at a full FIFO, and `RXW` returned its bytes
in the wrong order); see the design doc. Loading the display words with a plain
`lw` instead of building them from bytes (firmware only) then reached **45 ms**
(22.2 frames a second, 5.6 times the single-core 253 ms): `draw` 37.4 ms, 0.5 ms
above the wire, `read` 42.2 ms now the limit. Then the DMA engine took the word
moving off both cores: the frame stays **45 ms**, but core 1 spends only ~1.9 of its
37.6 ms draw time doing the work itself and core 0 waits 36.8 of its 42.7 ms
`f_read` for the channel (a poll when measured, a sleep in `waitirq` since);
see [DMA engine](dma-design.md). Streaming each block from the card straight to the
display by DMA, on one core, then reached **39 ms a frame**, faster than the two cores
(45 ms) and with the core ~6% busy. Board bring-up of the DMA also found, and fixed,
a hold-time bug in the SPI block's seamless reload (colour distortion on the
display).

## Ideas not built yet

* **Per-core flash-cache hit/miss counters.** Each tile has its own 8 KB, 4-way
  read-only flash cache (`rtl/flash/flash_cache.v`); nothing counts how it does. Two
  32-bit counters per cache (hits, misses), readable from a small register block,
  would show the miss ratio per core (a miss costs about 300 clocks on the
  single-bit flash, and a stalled CPU is what once overflowed the SD driver's RX
  FIFO), what the private caches cost against one shared cache (the RP2040 trade-off
  discussed in the design doc), and which program phases take the misses. Cost: a
  few dozen to ~100 LUTs and a new slave or a few `SPICFG`-style registers; a new
  bitstream. Asked to be noted, not started.
* The DMA wait is interrupt-driven now (a sleep in `waitirq`, see
  [DMA engine](dma-design.md#waiting-for-a-channel)); an asynchronous driver API that
  lets a core do other work between starting a transfer and waiting for it is the
  use of that, and none of the example programs has such work yet.
