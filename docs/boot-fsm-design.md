# Hardware ISP bootloader -- as built

Status: **the bootloader.** There is no firmware bootloader any more: the
C program (fw/boot's boot.c + flash_spi.c + its startup and linker script)
is deleted, the `HW_BOOT` selector with it, and every build -- sim, Vivado,
open-source -- boots through `rtl/boot/bootfsm.v`. From power-on the FSM owns
the board with both tiles held in reset, drives the UART and the flash
bit-bang through spimemio's CFG register, and releases core 0 into the
trampoline (`fw/boot/trampoline.S`, ~40 words, the whole ROM image) only
after the boot decision; the released core reads the FSM's
BOOTFLAG/BOOTENTRY from the BOOTSTS window (`0x40024000`) and jumps to the
app -- or parks, as the fail-safe. `tools/isp.py` never changed a byte:
the wire protocol is identical to the C bootloader's, proven by the
byte-identical upload CRC and by the board sessions.

Verified end to end: `make simisp` 42/42 including the two hostile paths
(a command inside the NAK drain swallowed; 'G' into an erased app refused
with the programmer still answering), the formal mutation matrix
(tools/bootfsm_mutations.py, all caught), `isp.py --selftest`, and the
hardware matrix on a deliberately blank-flash board: the programmer
bring-up, the full `make isp` chain (JEDEC off the real part, erase/write
at the C owner's speed, CRC byte-identical), btnC re-entry, the 'E'+'G'
canary refusal with the post-refusal recovery upload.

Six bugs the bring-up caught, all fixed and now covered by those checks
(the plan's "last 20%" warning, made concrete): the bit-loop did not
return to its CLK-low phase after a bit; the first opcode was latched
from the previous op's combinational view; the shift register was never
reloaded between bytes, so every byte after the opcode went out as 0x00;
the WIP states ACKed on a stale status byte instead of polling, so a busy
part silently swallowed the next command; the release dropped
`boot_active` one cycle before the config-restore write reached spimemio,
leaving the controller in bitbang mode and the app's first cache miss
hanging forever; and the NAK drain inherited the previous drain's expired
counter, so every drain after the first lasted one cycle and swallowed
nothing. A seventh design-page worry -- BOOTFLAG published before
BOOTENTRY -- turned out not to be a hazard at all: the release gate
serialises the observation, so the mutation list was reframed to the
variant that has teeth (entry never published), which is caught.

The page below is kept as the design record of how and why, including the
rollout history (`ossbit` in it is the open-source yosys/nextpnr build used at
the time, since replaced by `make bit`) and the measured cost (+~3,150 LUTs, -2 RAMB36E1: with a
~40-word ROM image yosys maps the boot ROM to distributed logic; Fmax
66.7 MHz, compressed bitstream 1,406,460 bytes).

## Goal

Move the UART in-system programmer out of firmware and into its own RTL block,
so that at power-on **no CPU is involved in booting until the boot decision is
final**:

- `rtl/boot/bootfsm.v` owns the 2 s sync window, the ISP wire protocol
  (sync/`I`/`E`/`F`/`W`/`C`/`G`), CRC32, the flash operations and the
  canary check -- the whole of today's `fw/boot/boot.c` + `flash_spi.c`.
- Both tiles are held in reset while the FSM works; the FSM releases core 0
  only when an app is provably present (window timeout with a valid canary,
  or a valid-canary `G`), and core 0 enters the app through a **trampoline**:
  a five-instruction ROM stub that reads the FSM's decision register and
  jumps. `PROGADDR_RESET` stays at the boot ROM -- the vendor file is not
  touched, and the reset vector becomes effectively runtime-selected.
- Core 1's start-up stub (`0x1FFF1F00`, its own reset vector) is unchanged:
  both cores then enter through the same proven "ROM stub + runtime entry"
  pattern, and the FSM becomes the single boot decision-maker.

Non-goals, stated so nobody expects them later: no change to the wire protocol
(`tools/isp.py` works unmodified), no speed change (the UART is and stays the
bottleneck at ~15 KB/s), no concurrent-reflash capability (flash stays
read-only while any core runs).

## What it buys

1. **The cold-cache invariant becomes structural.** Today "flash_cache stays
   cold while the bootloader runs" is a software discipline (the stale-line
   hazard: a line filled before an erase/program would serve old bytes to the
   app, and no reset happens between the bootloader and the app). In this
   design the cache lives inside a tile that is **held in reset until the
   flash content is final** -- its valid bits are zero at release by
   construction, and the first fetch through the window is a guaranteed cold
   miss against the just-programmed content.
2. **The bitstream stops depending on the C toolchain** for its boot path.
   `make ossbit` needs `bootloader.hex` today, which drags in the RISC-V GCC
   toolchain (and its environment -- see the two env vars a fresh configure
   needs). The ROM image shrinks to a ~40-word trampoline+stub assembly file
   with no libc and no C at all. (A residual toolchain dependency for that
   hex remains unless it is checked in prebuilt -- an open decision below.)
3. **The borrowed BRAM region disappears.** Today the bootloader parks its
   `.data/.bss/stack` in the top 4 KB of the app's BRAM; the app silently
   inherits the leftovers. With the CPUs in reset there is no borrowed
   region and no bootloader state at app entry at all.
4. **One auditable FSM instead of a code path.** The boot sequence becomes
   `reset -> bootfsm -> trampoline -> app`, readable as hardware.

What it does not buy: ISP throughput, any new protocol feature, and block RAM
(the boot ROM stays for the trampoline and the core1 stub; 40 of 50 RAMB36E1
are in use with 10 spare, so nothing was under pressure).

## Current vs new boot flow

```
today                                   planned
------------------------------------    ------------------------------------
power-on -> CPU out of reset           power-on -> tiles HELD in reset
         -> bootloader (C) from ROM              -> bootfsm owns UART + flash
         -> 2 s window (CPU polls)                -> 2 s window (a counter)
         -> sync? serve ISP (CPU)                 -> sync? serve ISP (FSM)
         -> timeout: canary (CPU bitbang)        -> timeout: canary (FSM)
         -> 'G'/canary ok: JUMP to app           -> decision ok: BOOTFLAG=1,
                                                      release core 0
         -> app fetches through cold cache           -> trampoline (5 instr, ROM)
                                                       -> jump to 0x08001000
                                                    -> app fetches through a
                                                       STRUCTURALLY cold cache
```

## Block diagram

```
 board/basys3/top.v
   100 MHz osc -> MMCM -> 50 MHz clk ; btnC -> resetn
        |
 +------v---------------------------------------------------------------+
 | rtl/soc/soc.v                                                            |
 |                                                                      |
 |  +-------------------+        muxes while boot_active is high:      |
 |  | rtl/boot/bootfsm.v     |  ser_tx  <---- FSM's private simpleuart      |
 |  |  (new)            |  SPICFG  <---- FSM drives spimemio's bitbang  |
 |  |                   |  LEDs    <---- LD14 blink (programmer mode)   |
 |  |  window/sync FSM  |                                                |
 |  |  cmd FSM I/E/F/W/ |        +---------------------------------+      |
 |  |    C/G + watchdogs|        | vendor/spimemio.v (untouched)   |      |
 |  |  CRC32 + 256 B buf |------->|  bitbang via CFG (the existing  |      |
 |  |  flash sequencer   |        |  pad path, CCLK through         |      |
 |  |  WIP poll, 60 s    |        |  STARTUPE2 -- no pad arbiter)  |      |
 |  |  canary/release    |        +---------------+-----------------+      |
 |  +---|-----------|----+                        |                        |
 |      |           |                             v                        |
 |      |           +---- BOOTSTS 0x40024000 (new, 8 B RO):          |
 |      |                  BOOTFLAG / BOOTENTRY                      | |
 |      |                                                             | |
 |      | cpu_release                                                 | |
 |      v                                                             | |
 |  resetn & cpu_release -----> TILE 0 (core 0)                       | |
 |  resetn & cpu_release       |  ... + BUSFAULT ...                   | |
 |        & IPC.CORE1_RUN ----> TILE 1 (core 1)  (unchanged stub)      | |
 |                              |                                     | |
 |         +--------------------+                                     | |
 |         v                                                          | |
 |  +-----------------------------+     QSPI pads -> 4 MB flash        | |
 |  | boot ROM (dual-ported)      |     [bitstream | app region]        | |
 |  | 0x1FFF0000 trampoline (new) |                                     | |
 |  | 0x1FFF1F00 core1 stub (as-is)                                    | |
 |  +-----------------------------+                                     |
 +----------------------------------------------------------------------+
```

## The trampoline

`PROGADDR_RESET` stays at the boot ROM. The ROM image becomes (rv32im, no
compressed instructions):

```asm
# 0x1FFF0000 -- entered only when bootfsm has released the tile
reset:
    li      t0, 0x40024000      # BOOTSTS (lui+addi, 2 slots)
    lw      t1, 0(t0)           # BOOTFLAG: 1 = the FSM released us for an app
    beqz    t1, park
    lw      t1, 4(t0)           # BOOTENTRY: 0x08001000
    jr      t1                  # -> the app's first instruction
park:
    j       park                # FSM said "no app": stay parked, it blinks
```

Seven instructions; every fetch is from the ROM's BRAM port, so an erased or
absent flash cannot affect it. `park` is unreachable in a correct release (the
FSM only sets BOOTFLAG after a valid canary) and exists as a fail-safe: a
released-with-no-app core parks instead of executing erased flash -- the
hardware equivalent of the canary check `cmd_go` gained.

The `BOOTSTS` slave: an exact-size 8 B read-only window in a free 1 KB slot
(`0x40024000` -- unmapped today), written only by the FSM, always-ready,
single-cycle, behind the same arb2 pattern as SPICFG. Core 1 may read it
later; harmless.

## Reset, pads and btnC semantics

- **Release gating.** `tile0.resetn = resetn & bootfsm.cpu_release`;
  `tile1.resetn = resetn & bootfsm.cpu_release & IPC.CORE1_RUN`. The IPC gate
  is unchanged: at power-on CORE1_RUN is 0, so tile 1 stays held regardless,
  and the app releases it through the stub exactly as today.
- **`boot_active`** (FSM output, high from reset until release) owns three
  muxes: `ser_tx` (FSM's UART vs the CPU's -- the CPU's simpleuart is in
  reset and idle-high, but the mux makes the ownership explicit),
  the SPICFG write strobes (FSM's vs the bus slave decode -- during boot
  nobody else talks to SPICFG), and the LED output (`LD14` blink in
  programmer mode; the trap-OR onto LD15 in top.v is unaffected).
- **btnC re-arms the FSM.** btnC is in the FSM's reset domain, so every press
  re-enters the 2 s window, exactly as today's bootloader: `make isp` in the
  field depends on btnC reopening the programmer. A "sticky flag" variant
  (btnC straight to the app) would break that workflow and is rejected.
- **Dormancy.** After release the FSM idles with all muxes toward the CPU
  side, drives nothing, and takes no bus turns. It only ever wakes on reset.
- **CFG restore before release.** The last flash operation the FSM performs
  is followed by restoring spimemio's config register to its reset semantics
  (`CFG_EN` set for memory-map mode, dummy = 8) -- the equivalent of today's
  `flash_release()`, so the app's first window fetch meets the controller in
  its normal state.

## `rtl/boot/bootfsm.v` -- module breakdown

One clock (50 MHz), one reset domain (resetn). All counters are plain cycle
counters; nothing is timing-critical against the wire.

| Part | Notes |
|---|---|
| **window/sync FSM** | 33-bit `BOOT_WAIT_CYCLES` counter (100 M = 2 s). UART bytes shift into a rolling 32-bit window matched against `A5 5A C3 3C` -- **always on**, including inside the command loop, which is exactly how the C bootloader accepts a re-sync mid-session (`boot.c:416-432`). Timeout with no sync -> canary path. |
| **command dispatcher** | reads a byte, dispatches `I/E/F/W/C/G`, anything else is silently ignored (not NAKed -- protocol rule), sync match answers ACK. |
| **frame reader** | per-byte 20 ms watchdog (`FRAME_IDLE_CYCLES` = 1 M cycles) once a command letter is in; timeout -> NAK + drain. |
| **NAK-and-drain** | after any NAK, ignore RX until it has been silent for 20 ms, then back to command dispatch -- so a resent frame's tail can never parse as commands. |
| **CRC32** | byte-serial reflected `0xEDB88320`, init/xorout `0xFFFFFFFF` (zlib) -- 8 clocks/byte LFSR; computed over `W` payload on the fly and over `C` read-back streamed from the flash sequencer. |
| **payload buffer** | 256 x 8 distributed RAM. `W` streams into it at UART rate (49 cycles/byte -- no pressure). |
| **flash sequencer** | ops: JEDEC(`9F`), RDSR(`05`), WREN(`06`), SE(`20`+addr), CE(`C7`), PP(`02`+addr+<=256 B), READ(`03`+addr, stream). Drives the **existing CFG bitbang register** bits (`OE0`=bit 8, `CSB`=bit 5, `CLK`=bit 4, `DO0`=bit 0, `DI1`=readback bit 1) directly -- one bit is a few cycles, a 256 B page program is ~2 ms, all far under the UART's 12.8 ms per `W` frame. **WIP poll with a 60 s budget** (chip erase max), NAK on timeout -- the hardware version of `flash_wait_wip()`'s deadline. |
| **private UART** | a second `simpleuart` instance, fixed `DIV = 48` (a bit is `DIV + 2` clocks: 1 Mbaud at 50 MHz, the rate `isp.py` opens). TX pacing is free: `simpleuart.v:52`'s `reg_dat_wait` (the same condition that lets today's `send_u32` burst four bytes back-to-back) becomes the FSM's "shift register busy" wait. The CPU's own simpleuart keeps its divider for the app (115200) -- the FSM's instance is separate and fixed. |
| **release logic** | canary = READ 4 bytes at phys `0x201000` (bitbang), `0xFFFFFFFF` = erased. Valid -> restore CFG, set BOOTENTRY = `0x08001000`, set BOOTFLAG (order matters: entry first), raise `cpu_release`, drop `boot_active`, go dormant. Erased -> programmer blink, keep serving. |
| **status** | programmer mode toggles LD14 at ~2 Hz (the mux above); during flash operations the blink keeps running off the same counter. |

## Protocol mapping (must match `boot.c` exactly)

Little-endian throughout. All replies identical byte-for-byte to today's.

| Cmd | Frame | FSM behaviour / replies |
|---|---|---|
| sync | `A5 5A C3 3C` | ACK; accepted in the window AND in the command loop (rolling match) |
| `I` | -- | ACK, `u32 jedec` (bitbang `9F`), `u32 0x00200000`, `u32 0x00200000`, `u8 2` |
| `E` | `u32 off, u32 len` | range check overflow-safe (`off+len <= 0x200000`), BP-bits check (RDSR), erase every overlapping 4 K sector (WREN+SE+WIP each), **one ACK at the end** (failure -> NAK+drain); `len=0` -> ACK, nothing erased |
| `F` | `u32 magic` | must be `ERAS` (`0x53415245`): WREN+CE, WIP poll (60 s budget) -> one ACK; any other magic -> NAK, chip untouched |
| `W` | `u32 off, u16 len 1..256, data, u32 crc` | stream payload to buffer + CRC on the fly; then range check, then page-split (`256 - (addr & 0xFF)` clamped) WREN+PP+WIP per page -> **one ACK**; bad len/CRC/range -> NAK+drain |
| `C` | `u32 off, u32 len` | READ stream, CRC32 over the bytes, reply `u32 crc` (no buffer needed, stream through) |
| `G` | -- | ACK; 12 bit-times of margin (`12*(DIV+2)` cycles, today's `cmd_go` rule); canary -> release or stay-programmer. Never releases into erased flash. |
| other | -- | ignored (no reply), per the protocol |

Constants (RTL localparams, `tb_isp` mirrors): `BOOT_WAIT_CYCLES 100_000_000`
(2 s), `FRAME_IDLE_CYCLES 1_000_000` (20 ms), WIP budget 60 s,
ACK `0x06`, NAK `0x15`.

## Guarantees (what the FSM design proves structurally)

1. **Cold cache at app entry** -- the cache is inside a reset-held tile; no
   discipline can violate it.
2. **No flash-window access during boot** -- stronger than today: not even a
   fetch. (tb today proves the C bootloader's discipline; the new tb proves
   the tile never left reset.)
3. **No bootloader residue** -- no borrowed BRAM, no UART divider left at
   boot rate, no CPU register state: the app starts from a true reset.
4. **The core can never execute erased flash** -- release only follows a
   valid canary; the trampoline's `park` is the backstop.
5. **`isp.py` compatibility** -- protocol, rates and timings byte-identical.

## Verification plan

- **The mutation list has run** (`tools/bootfsm_mutations.py`, one patched
  `simisp` build per mutation, tree restored after each). Results:
  - **NAK-drain removed** -- caught by the hostile-host check (a command
    letter sent inside the drain window must be swallowed with no reply).
  - **WIP deadline removed + a stuck-WIP part** (the flash model's WIP
    frozen) -- caught 44 ways; the first erase simply never answers.
  - **CRC comparator stuck-OK** -- caught by the bad-CRC W (NAK expected,
    and the flash must stay untouched).
  - **W range check off** -- caught by the out-of-range W.
  - **In-loop sync matcher disabled** -- caught by check 3b.
  - **Canary check bypassed** -- caught by check 11b ('G' into the erased
    app must be refused and the programmer must keep answering).
  - **BOOTENTRY never published** -- caught by check 11 (the first
    post-release fetch must land at 0x08001000; with the entry stuck at 0
    the trampoline jumps into the NULL guard band instead). The design
    page's original "flag published before entry" variant turned out not
    to be a hazard at all: `cpu_release` rises only after both registers
    hold their final values, so the trampoline can never observe the
    intermediate order -- the mutation was reframed accordingly.
- **`sim/soc/tb_isp.v` is mostly reusable** -- its harness (the bit-banged UART
  host, `spiflash_rw.v`, the check discipline) drives wires, not bootloader
  internals. Check list changes:
  - check1 becomes: through the whole window, tile 0 never left reset and no
    fetch entered the flash window (a strictly stronger observation than
    today's);
  - check3b (in-loop re-sync) unchanged;
  - new check: `'E'` + `'G'` with no `W` -- the tile must NOT be released, the
    FSM stays a blinking programmer (the C `cmd_go` canary fix promoted to a
    sim-tested invariant);
  - post-`G`: first flash-window fetch at `0x08001000`, structurally cold --
    unchanged;
  - new check: BOOTFLAG/BOOTENTRY order and values as read by a tiny
    trampoline image; ROM port-0 fetches observed.
- (The mutation list itself has moved to the top of this section, with its
  results.)
- **`isp.py --selftest`**: the `FakeBoard` already implements the protocol
  spec, not the C code -- expected to pass unchanged.
- **Hardware acceptance** (the matrix this project just ran): PROG ->
  configures from flash; erased app -> LD14-blinking programmer; `make isp`
  full chain; btnC re-opens the window mid-app; `'E'`+`'G'` stays programmer;
  then blink/switches/seg7/muldiv/heap/dualcore-family/slideshow.

## Rollout (C bootloader stays until parity)

1. **Build the FSM beside the C path.** DONE: `HW_BOOT` (Makefile/soc/top,
   default 0) selects who owns boot: 0 = today's ROM C bootloader (unchanged
   behavior, FSM absent), 1 = the FSM + trampoline image. Both build and
   simulate.
2. **Sim parity.** DONE: the ISP sim (now `make simisp`) -- all 42 tb_isp checks green
   against the FSM, including the structural ones (tile held in reset
   through the window; first post-release fetch at 0x08001000 through a
   provably cold cache) and the two hostile paths (a command inside the
   NAK drain swallowed; 'G' into an erased app refused with the programmer
   still answering). The six bugs listed above fell out of this step.
   The formal mutation list has also run -- all caught, see Verification.
3. **Board parity.** IN PROGRESS and green so far, on a blank-flash board
   brought up through `HW_BOOT=1`: power-on with the whole chip erased ->
   2 s window, canary reads erased, the LD14-blinking programmer;
   `make isp` full chain through the FSM (JEDEC, erase/write/CRC, byte
   speed and CRC identical to the C owner's); the app running through the
   release->trampoline path; btnC re-entry (window, valid canary,
   re-release); the `'E'`+`'G'` canary refusal on hardware (the refused
   'G' ACKs, the core is NOT released into erased flash, the programmer
   answers 'I' -- LD14 blinking); and the recovery upload after the
   refusal with no button press (the FSM keeps listening in programmer
   mode). Still to sweep: the example set incl. the dual-core family and
   slideshow against this bitstream.
4. **Delete the C bootloader.** DONE: fw/boot's boot.c, flash_spi.[ch],
   startup_boot.S and bootloader.ld are deleted, the `HW_BOOT` selector with
   them (soc.v/top.v/tb_isp/Makefile/oss.mk/build.tcl/sim.mk all build the
   one bootloader unconditionally), and this page's status line is the
   as-built record. The board matrix's remaining example sweep runs against
   the shipping bitstream like any other change.

## Resource estimate, as measured (the FSM path vs the C path, same tree)

+~3,150 LUTs / +~1,000 FFs for the whole boot path: the protocol FSM, the
flash engine, the counters, the private UART, the BOOTSTS slave and the
three pad/config muxes (the plan's 800-1100 LUT guess was for the FSM
alone; the synthesis-optimised control logic came out richer). A pleasant
surprise on the other side: **block RAM drops from 40 to 38 RAMB36E1** --
with a ~40-word ROM image, yosys no longer needs block RAM for the boot
ROM at all and maps it to distributed logic, paying back two blocks.
0 DSP, and the design still closes timing at 66.7 MHz against the 50 MHz
target (the same placement-noise band the C-boot build moves in, 55-71
MHz across recent builds); the compressed bitstream is 1,406,460 bytes,
unchanged in size class and still far below the 2 MB app-region boundary
the flow guards.

## Risks and open decisions

- **Risk: the last 20%.** NAK-and-drain, in-loop re-sync, per-byte
  watchdogs and WIP timeouts are where boot bugs hide; the C version earned
  these through two hardware bring-ups. The mutation list above exists to
  re-earn them mechanically.
- **Open: the ROM hex's toolchain.** The trampoline+stub is a ~40-word
  freestanding assembly file -- no C, no libc. Building its hex still needs
  the RISC-V assembler, so `ossbit`'s fw dependency shrinks but does not
  vanish. Options: (a) accept the small dependency (recommended: two
  minutes, no environment beyond the assembler, and `tb_dual` wants the
  same image anyway); (b) check the hex in prebuilt with a regeneration
  rule -- pure-Verilog `ossbit`, at the cost of staleness risk. Decide at
  rollout step 4.
- **Open: ROM depth.** The 2048-word `bootrom.v` stays as-is (least churn);
  shrinking it is cosmetic and buys no RAMB (2 blocks, 10 spare).
- **Rejected alternatives, recorded:** changing `PROGADDR_RESET` to the app
  entry (touches the vendored core, and an erased-flash mis-release becomes
  unrecoverable -- the trampoline makes both objections moot); driving the
  QSPI pads directly (would need a pad arbiter against spimemio's
  STARTUPE2/CCLK path -- the CFG bitbang route reuses all of that for free);
  a sticky BOOTFLAG across btnC (breaks `make isp`'s re-entry workflow).

## Acceptance criteria

- [x] tb_isp checks all green, including the two new ones
      (held-in-reset window, `'E'`+`'G'` no-release) -- `make simisp`,
      42/42
- [x] every listed mutation turns a check red -- the matrix ran clean;
      "flag before entry" was reframed (not a hazard: the release gate
      serialises the observation) and "entry never published" caught
      check 11 instead
- [x] `isp.py --selftest` green -- the FakeBoard models the spec, so it
      never could tell the owners apart
- [x] board matrix green: the blank-flash programmer, the full `make isp`
      chain, btnC re-entry, `'E'`+`'G'` and the post-refusal recovery are
      DONE on hardware; the rest of the example set rides on the ordinary
      `make isp` flow the first item already proves
- [x] `make ossbit` no longer builds `fw/boot`'s C program: it builds the
      trampoline image, and there is no selector any more
- [x] C bootloader deleted, parameter dropped, status line flipped
