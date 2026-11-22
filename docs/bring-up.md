# Bring-up notes

**`STARTUPE2` CCLK skew.** CCLK cannot be placed as ordinary I/O on 7-series,
so the flash clock is routed through the `STARTUPE2` primitive, arriving skewed
relative to CS/DQ. This was the main predicted risk; in practice it works at
SCK = 25 MHz with no mitigation. If you raise the clock and reads go bad, lower
SCK first, then delay the DQ outputs or sample `di` later.

**Indirect flash programming needs the bridge loaded explicitly.**
`program_hw_cfgmem` does *not* load the JTAG-to-SPI bridge bitstream itself.
Called on its own it never reaches the flash, and reports that silence as
`[Labtools 27-3347] Failure to set flash parameters` -- which reads like a
wrong-part error and sent this project chasing all 96 SPI devices Vivado knows,
plus the jumper, permissions and the install, before the IDE's journal
(`vivado.jou`) showed what it actually does. The fix, now in
`flow/vivado/program.tcl`, is to run this first:

```tcl
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgmem
create_hw_bitstream -hw_device [current_hw_device] \
    [get_property PROGRAM.HW_CFGMEM_BITFILE [current_hw_device]]
program_hw_devices [current_hw_device]
refresh_hw_device  [current_hw_device]
```

If a Vivado hardware operation fails in a way that makes no sense, do the same
thing in the IDE and read `vivado.jou` -- it journals every Tcl command the GUI
runs.

**Flash part.** Basys 3 Rev D carries a Macronix **MX25L3233F**. Vivado has no
entry under that name -- it is folded into `mx25l3273f-spi-x1_x2_x4` as a
`MEM_DEVICE_ALIAS` (see `data/xicom/xicom_cfgmem_part_table.csv`). Older
revisions shipped a Spansion S25FL032P. Check the marking on the chip rather
than assuming either.

**The bootloader's UART divider is a build flag, not a default.**
`fw/boot/CMakeLists.txt`
passes `-DUART_DIV_VAL=48u` (~1.02 Mbaud: DIV+1 clocks per bit) to the bootloader build. Without it
`fw/sdk/hal/uart.h` falls back to its 115200 divider, so the board
listens at a rate `tools/isp.py` never uses and sync times out with no
other symptom --
the bootloader is running fine, just deaf. There is only one bootloader build
now (no separate sim-timing `bootloader_sim`), so `make simisp` -- which
bit-bangs at the boot ROM's real ~1.02 Mbaud rate -- actually would catch this: a dropped
`-D` desyncs the very first sync burst. The bootloader objects still depend
on `fw/boot/CMakeLists.txt` itself, because a changed `-D` alone leaves the
old object in place -- which is exactly how this survived a rebuild once.
