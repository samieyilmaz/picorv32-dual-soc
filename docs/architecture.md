# Architecture

This page is the map of the whole machine: what is in the FPGA, how the pieces
are wired, how the clock and reset are made, and how the CPU is configured.
The per-block register details live in [Peripherals](peripherals.md) and the
address map in [Memory map](memory-map.md); the power-on sequence and the
flash layout are in [Boot and flash layout](boot-and-flash.md).

## Block diagram

```
 100 MHz osc (W5)                                       board/basys3/top.v
        |
   MMCME2_BASE  100 -> 50 MHz  --BUFG-->  clk          (clock + reset + pads)
        |                                   |
   btnC, MMCM lock --sync--> resetn (held 1024 clks after lock)
                                            |
 +------------------------------------------v-----------------------------+
 | rtl/soc.v                                                              |
 |                                                                        |
 |   picorv32 (rv32im, IRQ, 50 MHz)                                       |
 |        |  mem_valid / mem_ready / mem_addr / mem_wdata / mem_wstrb     |
 |        v                                                               |
 |   address decode (exact-size regions) --- unmapped_sel (acked) ---+    |
 |        |                                                          |    |
 |        +--> BRAM 32 KB  0x20000000   (.data/.bss/stack/IRQ header)|    |
 |        +--> heap BRAM 32 KB 0x30000000                            |    |
 |        +--> boot ROM 8 KB 0x1FFF0000 (trampoline + core 1 stub)     |    |
 |        +--> flash window 2 MB 0x08000000                          |    |
 |        |        flash_cache (8 KB, 4-way) --> spimemio --+        |    |
 |        |                                                 |        |    |
 |        +--> UART, LED, switches, buttons, 7-segment,     |        |    |
 |        |    SPI x2, JA GPIO, I2C, SPICFG (0x40023C00)    |        |    |
 |        +--> BUSFAULT (0xE000ED00) <------ records -------+--------+    |
 |                                                          |             |
 +----------------------------------------------------------|-------------+
                                                            v
                       4 x IOBUF (QSPI data) + STARTUPE2 (CCLK) + CS  --> 4 MB flash
```

Everything the CPU can reach is on one 32-bit bus; what is arbitrated and what
is not changed with the dual-core work (see
[Dual-core design](dual-core-design.md)): inside a tile the CPU is the only
master, so RAM, heap, cache and BUSFAULT answer with no arbitration, but every
slave the two tiles share (each peripheral, the IPC block, the mailbox RAM,
the boot ROM excepted) sits behind its own 2:1 round-robin arbiter, and the
two caches' misses meet at a round-robin arbiter in front of `spimemio`. Two
cores reaching different shared slaves proceed in parallel; reaching the same
one, one waits (`mem_ready` low). The flash is reached two ways: memory-mapped
(through `flash_cache` and `spimemio`, used for execute-in-place) and by
bit-banging the SPI pins through the `SPICFG` register (used only by the
hardware bootloader, `rtl/bootfsm.v`, see [In-system programming](in-system-programming.md)).

The diagram above is the single-core picture it grew from. Since the dual-core
extension the SoC is two instances of the tile around this uncore, each with
its own RAM, heap, cache, BUSFAULT and timer; the uncore's shared slaves, the
boot ROM (dual-ported, one port per tile) and the IPC block are the parts the
two cores meet at. [Dual-core design](dual-core-design.md) has the two-tile
diagram and the rationale.

## Modules

| File | Role |
|---|---|
| `board/basys3/top.v` | Board top level: MMCM, reset, STARTUPE2, QSPI IOBUFs, all pin ports |
| `rtl/soc.v` | Uncore: `bootfsm`, boot ROM, peripherals, `spimemio`/`SPICFG`, decode and read-data mux for the shared slaves, the access-mask enforcement and the two arbiters below; instantiates the two tiles |
| `rtl/tile.v` | CPU tile: picorv32, main and heap BRAM, `flash_cache`, BUSFAULT, the tile-local decode; forwards every other address to the uncore |
| `rtl/arb2.v` | 2:1 round-robin arbiter, one in front of every shared slave but the three below (`arb3`); serves one transaction at a time and never lets either core starve the other |
| `rtl/arb3.v` | 3:1 round-robin arbiter, `arb2` with the DMA engine as a third master; in front of the two SPI blocks and the mailbox RAM, the only slaves the engine reaches |
| `rtl/dma.v` | DMA engine: four channels, one bus-master port, paced by the SPI FIFOs' data requests; see [DMA engine](dma-design.md) |
| `rtl/arb_flash.v` | Round-robin arbiter between the two tiles' `flash_cache` misses, in front of `spimemio` |
| `rtl/ipc.v` | IPC block: `CORE_ID`, 16 hardware locks, two 32-word FIFOs, doorbell, core1 run/entry with the stop handshake, `IRQ_ROUTE`, `ACCESS`; see [Dual-core design](dual-core-design.md) and [Peripherals](peripherals.md#ipc-block) |
| `rtl/vendor/picorv32.v` | The CPU (unmodified upstream, ISC) |
| `rtl/vendor/spimemio.v` | QSPI flash controller: memory-mapped reads plus a bit-bang mode (unmodified upstream) |
| `rtl/vendor/simpleuart.v` | UART (unmodified upstream) |
| `rtl/flash_cache.v` | Read-only 8 KB 4-way cache in front of `spimemio`; see [Flash cache](flash-cache.md) |
| `rtl/bram.v` | byte-write-enabled block RAM; instantiated twice per tile (main RAM 32 KB, heap 32 KB) |
| `rtl/bootfsm.v` | The hardware ISP bootloader: holds both tiles in reset, owns the UART and the flash bit-bang through `SPICFG`, releases core 0 into the trampoline once the boot decision is made; see [Hardware bootloader](boot-fsm-design.md) |
| `rtl/bootrom.v` | 8 KB read-only ROM, initialised from `build/fw/trampoline.hex` at synthesis (the trampoline and core 1's stub, about 40 words); dual-ported, one read port per tile |
| `rtl/gpio_out.v` | Output register; used for the LEDs (16 bits) and the Pmod JA display pins (2 bits) |
| `rtl/gpio_in.v` | Debounced input block with edge-triggered interrupts; switches (16) and buttons (4) |
| `rtl/seg7.v` | 4-digit multiplexed 7-segment scanner: raw segment byte per digit, the font is firmware |
| `rtl/spi_master.v` | SPI master; instantiated twice (Pmod JA and Pmod JB) |
| `rtl/i2c_master.v` | I2C master, open-drain (Pmod JB top row) |
| `rtl/busfault.v` | Latches the first access to an unmapped address and raises IRQ 5 |

## Bus protocol

The CPU's native memory interface, unchanged:

- `mem_valid` + `mem_addr` + `mem_wstrb` (non-zero = write) go out; the access
  completes on the clock where `mem_ready` is high. `mem_instr` marks fetches.
- Every selectable region decodes **exact-size** (`in_region()` against a base
  and a bit count), not the 16 MB top-byte windows of the upstream reference
  SoC. An address that matches nothing hits `unmapped_sel`.
- **Every access is acknowledged, always.** Unmapped reads return zero and
  unmapped writes are dropped, but `mem_ready` still rises, so a stray pointer
  cannot hang the core; `rtl/busfault.v` records the first such address and
  raises IRQ 5 instead (see [The NULL guard band](memory-map.md#the-null-guard-band)).
  Writes into the read-only boot ROM and flash window are likewise dropped but
  acknowledged.
- BRAM, heap BRAM and boot ROM (reads) acknowledge with a registered `ready`
  one clock after selection. Most peripherals acknowledge combinationally in
  the same clock; the UART data register, both SPI data registers and the I2C
  control/data registers hold `mem_ready` low until their transfer finishes, so
  a write to them stalls the CPU for the length of the transfer. The flash
  window's ready comes from `flash_cache`: a short fixed latency on a hit, a
  full SPI line fill on a miss (see [Flash cache](flash-cache.md)).
- Reads go through a single `mem_rdata` mux at the end of `soc.v` that selects
  by the same `*_sel` signals.

## Clock and reset

`board/basys3/top.v` makes both, and nothing else in the design does:

- **Clock:** the 100 MHz oscillator feeds an `MMCME2_BASE` (VCO 1000 MHz,
  output divide 20) giving the single 50 MHz system clock on a `BUFG`. 50 MHz is
  chosen because `spimemio` toggles SCK once per system clock, so SCK = 25 MHz,
  and the Basys 3 flash caps the plain `0x03 READ` at 40 MHz: a 100 MHz system
  clock would drive it out of spec.
- **Reset:** `btnC` and the MMCM `LOCKED` signal are each passed through a
  two-flop synchroniser (`ASYNC_REG`). `resetn` is held low while the button is
  down or the MMCM is unlocked, and for 1024 clocks after both are fine, so the
  clock is stable before the CPU first fetches. `btnC` is therefore a full
  reset: `bootfsm` starts over and reopens its 2 s sync window.
- **Flash clock:** on 7-series the CCLK pin cannot be driven as ordinary I/O;
  `STARTUPE2` routes `flash_clk` to it (`USRCCLKO`, `USRCCLKTS` tied 0). This
  primitive is also why the open-source flow needs the openXC7 fork of nextpnr,
  see [Open-source flow](open-source-flow.md).
- **QSPI data lines:** four `IOBUF`s turn `spimemio`'s `oe`/`do`/`di` triplets
  into the bidirectional pins `QspiDB[3:0]`; chip select is a plain output.

## CPU configuration

picorv32 as instantiated in `rtl/soc.v`:

| Parameter | Value | Why |
|---|---|---|
| ISA | rv32im, no `c` | `COMPRESSED_ISA=0`; the toolchain flags must match (`-march=rv32im -mabi=ilp32`) |
| `ENABLE_FAST_MUL` / `ENABLE_DIV` | 1 / 1 | partial-product multiplier (4 DSP48E1) and a serial divider with no DSP cost |
| `BARREL_SHIFTER` | 1 | |
| `ENABLE_IRQ`, `ENABLE_IRQ_QREGS`, `ENABLE_IRQ_TIMER` | 1 | picorv32's own interrupt scheme with q-registers and the built-in countdown timer |
| `ENABLE_COUNTERS` | 1 (`COUNTERS64` 0) | `rdcycle`/`rdinstret`, 32-bit; wraps in ~86 s at 50 MHz |
| `CATCH_MISALIGN`, `CATCH_ILLINSN` | 1, 1 | misaligned access and illegal instruction raise IRQ 2 and IRQ 1 instead of trapping |
| `PROGADDR_RESET` | `0x1FFF0000` | boot ROM: core 0 enters the trampoline when `bootfsm` releases it; the trampoline jumps to the app |
| `PROGADDR_IRQ` | `0x20000080` | the IRQ entry stub in BRAM |
| `STACKADDR` | `0x20008000` | top of the main BRAM |
| `LATCHED_IRQ` | `0x00000007` | only the three core events stay latched; external lines are levels |

`soc.v` carries elaboration-time `$error` guards that the three addresses lie
inside the regions the decode table maps, so a hand edit that breaks the
boot/vector/stack layout fails at elaboration rather than on the board.

## Interrupts

Per core: since the dual-core work, lines 3 and 4 are routed per core
(`IRQ_ROUTE`) and 6 and 7 are per-core IPC sources.

| IRQ | Source | Notes |
|---|---|---|
| 0 | picorv32 timer | one-shot countdown (`timer` instruction), the core's own |
| 1 | `ebreak` / illegal instruction | core-internal |
| 2 | misaligned access / bus error | core-internal |
| 3 | `SWITCH` (`gpio_in`), routed by `IRQ_ROUTE` bits 1:0 | level, high while any `PEND` bit is set |
| 4 | `BUTTON` (`gpio_in`), routed by `IRQ_ROUTE` bits 3:2 | level, same |
| 5 | `BUSFAULT` | level, high while `PEND` is set |
| 6 | IPC: my RX FIFO not empty | per core, gated by that core's `FIFO_IE` |
| 7 | IPC: doorbell (`DB_PEND & DB_IE`) | per core, the inter-core wake-up |
| 8 | DMA: a finished channel with `IRQ_EN` | per core: the core that started the channel; level, cleared by writing `DMA->INTR` |
| 9..31 | free | tied to zero, the hook for future sources |

The external lines are **levels cleared by writing `PEND`** (or, for 6 and 7,
by draining the FIFO and clearing `DB_PEND`), not pulses, which
is why `LATCHED_IRQ` leaves bits 3..31 unlatched: with the default all-ones
latching the core would re-latch a still-high line on entry to the handler and
dispatch one spurious interrupt per event. The software side (a single vector,
a C dispatcher, weak per-IRQ handlers) is described in [Software](software.md).
