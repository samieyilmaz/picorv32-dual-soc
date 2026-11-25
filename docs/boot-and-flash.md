# Boot and flash layout

What happens between power-on and `main()`, and where everything sits in the
4 MB flash (Macronix MX25L3233F on the Basys 3, JEDEC ID `0xC22016`).

## At a glance

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/boot.en.svg"
</div>

## Power-on sequence

1. **The FPGA configures itself from the flash** on power-on or a **PROG**
   press. Jumper **JP1 must be in the QSPI position**; in JTAG position the
   board waits for a programmer instead.
2. **Clock and reset settle.** The MMCM locks, then `resetn` is held low for 1024
   more clocks (see [Architecture](architecture.md#clock-and-reset)).
3. **The hardware bootloader runs (`rtl/bootfsm.v`).** Both CPU tiles are
   held in reset while it owns the board: it drives the UART and the flash
   bit-bang itself, listens for up to 100,000,000 clocks (**2 s**) for the
   sync burst `A5 5A C3 3C` (LD14 lit -- no CPU is executing anywhere).
   - Sync received: it serves the wire protocol until the host sends `G`
     (see [In-system programming](in-system-programming.md)).
   - No sync: it reads the app's first instruction word at physical
     `0x201000` (bit-banged, never through the flash window). If that word
     is `0xFFFFFFFF` the region is erased, so it stays a programmer forever
     with **LD14 blinking**.
   - Otherwise it releases the tiles: core 0 enters the ROM at
     `0x1FFF0000`, which now holds only the **trampoline**
     (`fw/boot/trampoline.S`, baked into the bitstream from
     `build/fw/trampoline.hex`): five instructions that read the FSM's
     BOOTFLAG/BOOTENTRY (the BOOTSTS window) and jump to `0x08001000`.
     The boot ROM changes only with the bitstream; the **app** is what
     changes without touching the FPGA.
4. **The app's `Reset_Handler` runs** (below), then `main()`.

The bootloader never reads the memory-mapped flash window, and the tiles
are held in reset until the flash holds its final content, so
`flash_cache`
is still cold when the app takes its first fetch; this is asserted by
`sim/tb_isp.v`.

## What `Reset_Handler` does

`fw/sdk/picorv_soc/startup/startup.S`, executing in place from flash:

1. `sp` = top of BRAM, `gp` = `__global_pointer$`.
2. Copy the **IRQ header** (`.isr_vector` + `.itcm`, 4 KB at most) from flash
   into BRAM at `0x20000000`. Interrupts are masked at reset, so none can fire
   before this finishes.
3. Copy **`.data`** from flash into BRAM at `0x20001000`.
4. Zero **`.bss`**.
5. Set up the **mailbox RAM**, the memory both cores see: copy `.shared` from
   flash and zero `.shared_bss`. Only core 0's `Reset_Handler` does this, before
   `main()` and so before core 1 can run; core 1's own start-up
   (`core1_entry`) never touches them.
6. Call `SystemInit()` (weak, empty by default) and then `main()`. If `main()`
   returns, all 16 LEDs are lit and the CPU parks.

`.text` and `.rodata` are not copied: they execute and are read in place, every
fetch going through the cache.

Every instruction here is fetched over SPI, about 2.5 µs on a cold miss, so
these loops are kept short.

## Flash layout

```
Physical flash        Contents
0x000000 ──────────   FPGA bitstream
   ...                  Vivado (COMPRESS TRUE):  ~1.0 MB
                        open-source flow:        1,357,750 B (compressed)
   ...                free (erased, 0xFF)
0x1FFFFF
0x200000 ──────────   app region (2 MB), seen by the CPU at 0x08000000
  +0x0000               .isr_vector (128 B) + .itcm   -> copied into BRAM
  +0x1000               .boot  (Reset_Handler, the app entry, the canary word)
  ...                   .text, .rodata               -> executed/read in place
  ...                   initial values of .data      -> copied into BRAM
0x3FFFFF
```

- The CPU's flash window is `0x08000000–0x081FFFFF` (2 MB). `rtl/soc.v` adds the
  `FLASH_PHYS_BASE = 0x200000` bias when forming the physical address, so the
  linker still sees a `0x08000000` origin while the payload sits above the
  bitstream. See [Memory map](memory-map.md).
- **The bitstream and the app region must not overlap.** An *uncompressed*
  xc7a35t bitstream is 2,191,964 bytes, which does overrun 2 MB, so the
  open-source flow compresses it ([Open-source flow](open-source-flow.md)).
- UART upload only ever touches the app region, with the single deliberate
  exception of the full-chip erase `F`. The bitstream is changed only over JTAG
  (`make ossflash`, or `make mcs program` with Vivado).
- The `+2 MB` bias exists in several places that must be kept in step by hand:
  `FLASH_PHYS_BASE` in `rtl/soc.v`, `FLASH_OFFSET` in the top `Makefile`,
  `FLASH_BASE`/`APP_SIZE` in `rtl/bootfsm.v`, `tools/isp.py`,
  `sim/tb_isp.v` and the `FLASH` origin in the linker script.

## Reprogramming paths

| Want to change | Path | Touches |
|---|---|---|
| the app | `make isp APP=<name>` (UART, press btnC) | app region only |
| erase the app, stay bootable | `make ispclear` | app region only |
| the RTL or the bootloader | `make ossflash` (or `mcs program` with Vivado) | bitstream region |
| everything, start clean | `make ispwipe`, or `openFPGALoader --bulk-erase`, then JTAG | the whole chip |

After a full erase the board boots nothing until the bitstream is written again
over JTAG. A JTAG load without writing the flash (`make ossprogram`) runs the
design from volatile configuration memory until the next power cycle.
