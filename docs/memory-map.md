# Memory map

## Who sees what

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/memmap.en.svg"
</div>

The table below has every address, size and register block in detail.

## Address table

| CPU address | Size | Target |
|---|---|---|
| `0x00000000`–`0x07FFFFFF` | 128 MB | **Unmapped** — the NULL guard band (see below) |
| `0x08000000`–`0x081FFFFF` | 2 MB | Flash window, read-only, read through `flash_cache` → physical flash `0x200000`–`0x3FFFFF`; holds `.text`/`.rodata`, executed in place |
| `0x08001000` | — | App entry: `.boot`, the `Reset_Handler` the bootloader jumps to (`APP_ENTRY_ADDR`) |
| `0x1FFF0000`–`0x1FFF1FFF` | 8 KB | Boot ROM, read-only (writes dropped but acked), dual-ported (one read port per tile, no arbiter — `rtl/bootrom.v`): the trampoline core 0 enters after the hardware bootloader releases it (`PROGADDR_RESET`), and core 1's start-up stub at `0x1FFF1F00` (`PROGADDR_RESET_C1`) — the whole ROM image is `fw/boot/trampoline.S`, ~40 words |
| `0x20000000`–`0x20007FFF` | 32 KB | BRAM (`rtl/bram.v`): the IRQ header (`.isr_vector` at the base, `.itcm` at `0x20000080` = `PROGADDR_IRQ`), then `.data`, `.bss`, stack |
| `0x30000000`–`0x30007FFF` | 32 KB | Heap BRAM: a second, independent `rtl/bram.v` instance, dedicated to the heap only — see [Heap BRAM](peripherals.md#heap-bram) below |
| `0x40000000` | 4 B | UART clock divider |
| `0x40000004` | 4 B | UART data |
| `0x40000008` | — | **Unmapped** — reserved for a future UART `STATUS` register, deliberately not decoded (see [UART](peripherals.md#uart)) |
| `0x40020000` | 64 B | `LED` GPIO block (`rtl/gpio.v`): `OUT`/`OUT_SET`/`OUT_CLR`/`OUT_XOR` at `+0x0`..`+0xC`, then `IN`, `DIR`/`DIR_SET`/`DIR_CLR`, `IRQ_RISE`/`IRQ_FALL`/`IRQ_PEND` (see [GPIO](peripherals.md#gpio)); `OUT[15:0]` → LD0–LD15. The alias registers change bits in one write, so two cores writing different bits of the same block never undo each other |
| `0x40020400` | 64 B | `SWITCH` GPIO block, same layout: 16 input-only pins, debounced, IRQ 3 |
| `0x40020800` | 64 B | `BUTTON` GPIO block, same layout: 4 input-only pins, debounced, IRQ 4 |
| `0x40020C00` | 4 B | `SEG7` scanner register: 4-digit 7-segment, one raw segment byte per digit (`[8n+6:8n]` = segments A–G, `[8n+7]` = decimal point, 1 = lit), hardware scan (`rtl/seg7.v`); the font is firmware, `fw/devices/seg7/` |
| `0x40021000` | 4 B | `SPI` `DIV` — clock divider |
| `0x40021004` | 4 B | `SPI` `CTRL` — CPOL/CPHA/CS |
| `0x40021008` | 4 B | `SPI` `DATA` — blocking full-duplex byte transfer (`rtl/spi_master.v`), Pmod JA |
| `0x4002100C` | 4 B | `SPI` `STATUS` — busy + FIFO counts, read-only |
| `0x40021010` | 4 B | `SPI` `TXW` — queue 4 bytes into the TX FIFO (burst path) |
| `0x40021014` | 4 B | `SPI` `RXN` — clock N bytes in, clears the RX FIFO first |
| `0x40021018` | 4 B | `SPI` `RXW` — pop 4 bytes off the RX FIFO, blocking until 4 queued |
| `0x40021400` | 4 B | `SPI1` `DIV` — clock divider |
| `0x40021404` | 4 B | `SPI1` `CTRL` — CPOL/CPHA/CS |
| `0x40021408` | 4 B | `SPI1` `DATA` — blocking full-duplex byte transfer, second `rtl/spi_master.v` instance, Pmod JB |
| `0x4002140C` | 4 B | `SPI1` `STATUS` — same layout as `SPI` `STATUS` |
| `0x40021410` | 4 B | `SPI1` `TXW` — queue 4 bytes into the TX FIFO |
| `0x40021414` | 4 B | `SPI1` `RXN` — clock N bytes in, clears the RX FIFO first |
| `0x40021418` | 4 B | `SPI1` `RXW` — pop 4 bytes off the RX FIFO, blocking until 4 queued |
| `0x40021800` | 64 B | `JA_GPIO` GPIO block, same layout: the display's DC (bit 0) and RST (bit 1), Pmod JA |
| `0x40022000` | 4 B | `I2C` `DIV` — clock divider |
| `0x40022004` | 4 B | `I2C` `CTRL` — START/STOP/NACK/RXACK |
| `0x40022008` | 4 B | `I2C` `DATA` — blocking byte write/read (`rtl/i2c_master.v`), Pmod JB top row (JB7/JB8) |
| `0x4002200C` | — | **Unmapped** — reserved for a future `I2C` `STATUS`/IRQ register, deliberately not decoded (see [I2C master](peripherals.md#i2c-master-pmod-jb-top-row)) |
| `0x40023C00` | 4 B | `spimemio` config (quad / DDR / dummy cycles) — ours *is* the flash controller's config register |
| `0x40030000` | 4 KB | IPC block, the inter-core registers (see [Peripherals](peripherals.md#ipc-block) and [Dual-core design](dual-core-design.md)): `CORE_ID`, 16 locks, 2 FIFOs, doorbell, core1 run control, `IRQ_ROUTE`, `ACCESS` — open to both cores, always; IRQ 6 = this core's RX FIFO not empty, IRQ 7 = doorbell |
| `0x40040000` | 256 B | DMA engine registers: four channels (`SRC`/`DST`/`CNT`/`CTRL`/`STATUS` at `0x20*n`), `INTR` at `+0x80`, `ACTIVE` at `+0x84` (see [Peripherals](peripherals.md#dma-engine) and [DMA engine](dma-design.md)) — open to both cores like the IPC block; the engine itself cannot reach them; IRQ 8 = a channel's finish |
| `0x60000000` | 4 KB | Mailbox RAM, **lower half**: `.shared`/`.shared_bss` (the shared variables both cores see; `fw/sdk/picorv_soc/linker/picorv_soc.ld` places and guards them) |
| `0x60001000` | 4 KB | Mailbox RAM, **upper half**: the IPC layer's own fixed region (`fw/sdk/hal/ipc/ipc.h`) — the message pool's 47 blocks and the log ring; a program that uses neither leaves it alone |
| `0xE000ED00` | 16 B | `BUSFAULT` register block (`ADDR`/`INFO`/`PEND`), IRQ 5 — see [Bus fault recorder](peripherals.md#bus-fault-recorder) |

The DMA engine is a bus master of exactly three things: the two SPI blocks
(`0x40021000`/`0x40021400`, their `TXW`/`RXW`) and the mailbox RAM. A buffer it
is to read or fill must be in shared memory; a core's private RAM, its heap and
the flash are not on its bus. See [DMA engine](dma-design.md).

Two notes on the shared region. **The peripherals and the mailbox RAM are open
to both cores**, but each peripheral's `ACCESS[d]` register decides which
cores may use it — after reset that is core0 only, and `ipc_setup()` hands
some to core1 (or to both) and locks the assignment; a core the mask does not
allow gets an unmapped-style acknowledgement (reads 0, writes dropped,
recorded in its own BUSFAULT), and the IPC block and the mailbox RAM are
always open to both. **The two mailbox halves are one block RAM** (8 KB,
`MBOX_BASE` in `rtl/soc.v`), a block RAM that a reset does not clear, so
core0's `Reset_Handler` sets up both sections every run.

Peripherals are spaced 1 KB apart, but spacing is not decoding: each is decoded
exact-size (a 4 B or 16 B window), so the gaps between slots — and every
unimplemented register inside one, UART `+0x8` included — fall into the unmapped
catch-all and are recorded by `BUSFAULT` rather than reading zero.

BRAM, the boot ROM and the flash window are each decoded as an exact-size window (a
single bit-slice compare sized to match real backing capacity), not the
oversized 16 MB top-byte windows the upstream picosoc reference design
uses — that keeps an out-of-bounds access falling into the unmapped
catch-all (acked, reads as zero) instead of silently aliasing back into
real memory.

The firmware side of this table (`fw/sdk/picorv_soc/picorv_soc.h`)
is a hand-copy of `rtl/soc.v`'s decode table, so the two must be kept in sync
by hand; `rtl/soc.v` additionally asserts at elaboration time that
`PROGADDR_RESET` lands inside the boot ROM, `PROGADDR_IRQ` inside BRAM, and
`STACKADDR` at the top of BRAM.

## The NULL guard band

**Nothing is decoded below `0x08000000` — the bottom 128 MB of the map.** BRAM
could start at zero — it used to — but then address 0 was live, writable memory
holding the IRQ vector table, so a null-pointer store silently overwrote the
table and only surfaced later as a wild jump out of the dispatcher. Moving BRAM
to `0x20000000` and the flash window to `0x08000000` (the band grew from 64 KB
to its current 128 MB in the process) leaves everything below the flash window
to the unmapped catch-all, and every access that lands there is now
*reported*, not just survived:

| Access through a null pointer | Result |
|---|---|
| store | dropped by `unmapped_sel` (still acked, so no hang) — the vector table cannot be corrupted — **and recorded** by `BUSFAULT` (below), which raises IRQ 5 |
| read | returns zero **and recorded** by `BUSFAULT`, IRQ 5 |
| call | fetches `0x00000000`, an illegal instruction → `CATCH_ILLINSN` reports it as IRQ 1 (or `trap`/LD15 if interrupts are still masked) — the fetch itself is *also* an unmapped access, so `BUSFAULT` records it too, with `INFO`'s instruction-fetch bit set |

All three used to be survivable but only one — the call — was actually
*visible*: a null load returned a quiet zero and a null store vanished, with
nothing to tell a program either had happened. `rtl/busfault.v`, instantiated
once per tile in `rtl/tile.v` (`0xE000ED00` in each core's map), closes that
gap: it sits beside each tile's `ext_unmapped` and latches the **first**
access that decode does not claim — anywhere in the map, not just the guard
band — recording the address and
whether it was a write and/or an instruction fetch, then raising IRQ 5.
`unmapped_sel` itself is unchanged (still acks immediately, still reads zero);
the recorder only observes it. "First" matters because a second stray access
before the first is serviced only sets an overflow bit and leaves the
original address alone -- the first one is the one with diagnostic value.
See [Bus fault recorder](peripherals.md#bus-fault-recorder) for the register layout, and
`fw/sdk/picorv_soc/irq/irq.c`'s
`Fault_Handler` for how a program reports it (address, read/write/fetch, and
the overflow flag) over UART before parking.

The band spans everything below `0x08000000`, so struct-relative accesses off a
null base (`((struct foo *)0)->field`) land in it many times over. This was
verified in simulation by a retired full-SoC testbench that watched
`unmapped_sel` directly over a real app run (see [Verification status](verification.md)); the
property still holds by construction (`unmapped_sel` and `BUSFAULT` are
unchanged). The `dualcore_own` program of `make simdual` exercises the
recording of refused accesses in each core's `BUSFAULT`; a null-pointer
store, load or call from a real app is otherwise only checked on hardware.
Unlike the upstream
picosoc reference map, UART no longer shares `spimemio`'s address block:
picosoc packs UART's registers at spimemio+4/+8, which leaves no room to grow
UART without interleaving it further with a neighbour, so UART instead gets its
own base at the bottom of the peripheral region — see the UART rows of the table above. LED
sits at the bottom of the GPIO group (`0x40020000`) since picosoc's map has no
LED register of its own.

The flash device is 4 MB, so the CPU address `0x08000000` cannot be a flash
*offset* — it is a **CPU address**, and the decoder biases the window by +2 MB
to physical flash `0x200000`. That places the payload just above the FPGA
bitstream while `fw/sdk/picorv_soc/linker/picorv_soc.ld` keeps a clean
`0x08000000` origin.

**Several places hold that 2 MB offset, or a value locked to it, and must
agree:** the `FLASH_PHYS_BASE` parameter in `rtl/soc.v` (named now, not the
bare bit-concatenation it used to be), `FLASH_OFFSET` in both the top
`Makefile` and `fw/CMakeLists.txt` (the former passes it to the latter),
`FLASH_BASE` in `rtl/bootfsm.v` (the bootloader's app-region base, a literal
there, as are its `APP_SIZE`, `CANARY_PHYS` and `APP_ENTRY`; `tools/isp.py`
mirrors the base), and the CPU-side pair
`FLASH_BASE` in `rtl/soc.v` / `FLASH` in
`fw/sdk/picorv_soc/linker/picorv_soc.ld`, which must equal each other.
(`flow/vivado/mcs.tcl` holds no copy: JTAG carries the bitstream only, so the
image flow never needs the bias.)
These have to be trusted to "move together" by eye. `rtl/soc.v` also asserts
at elaboration time that its own `FLASH_PHYS_BASE` default is 2 MB-aligned
and that base+window fits inside the 4 MB device.

Note the base-vs-size trap this bias creates in `rtl/bootfsm.v`: its
`FLASH_BASE` (a base) and `APP_SIZE` (a size) are both `0x200000`
today, but only because the bias and the window happen to both be 2 MB — one
is not derived from the other. `tools/isp.py` has the same pair (a hardcoded `MAX_IMAGE`
size used only by its offline `--selftest` scaffolding, and the base the fake
board reports in its synthetic `'I'` reply); the real upload path never uses
either; it reads both base and size out of the real board's own `'I'` reply.
