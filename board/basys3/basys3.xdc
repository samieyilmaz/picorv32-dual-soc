## Digilent Basys 3 constraints for the PicoRV32 execute-in-place SoC.
## Pin assignments taken from Digilent's Basys-3-Master.xdc.

## ---------------- clock ----------------
set_property -dict { PACKAGE_PIN W5  IOSTANDARD LVCMOS33 } [get_ports clk100]
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports clk100]

## ---------------- LEDs ----------------
set_property -dict { PACKAGE_PIN U16 IOSTANDARD LVCMOS33 } [get_ports {led[0]}]
set_property -dict { PACKAGE_PIN E19 IOSTANDARD LVCMOS33 } [get_ports {led[1]}]
set_property -dict { PACKAGE_PIN U19 IOSTANDARD LVCMOS33 } [get_ports {led[2]}]
set_property -dict { PACKAGE_PIN V19 IOSTANDARD LVCMOS33 } [get_ports {led[3]}]
set_property -dict { PACKAGE_PIN W18 IOSTANDARD LVCMOS33 } [get_ports {led[4]}]
set_property -dict { PACKAGE_PIN U15 IOSTANDARD LVCMOS33 } [get_ports {led[5]}]
set_property -dict { PACKAGE_PIN U14 IOSTANDARD LVCMOS33 } [get_ports {led[6]}]
set_property -dict { PACKAGE_PIN V14 IOSTANDARD LVCMOS33 } [get_ports {led[7]}]
set_property -dict { PACKAGE_PIN V13 IOSTANDARD LVCMOS33 } [get_ports {led[8]}]
set_property -dict { PACKAGE_PIN V3  IOSTANDARD LVCMOS33 } [get_ports {led[9]}]
set_property -dict { PACKAGE_PIN W3  IOSTANDARD LVCMOS33 } [get_ports {led[10]}]
set_property -dict { PACKAGE_PIN U3  IOSTANDARD LVCMOS33 } [get_ports {led[11]}]
set_property -dict { PACKAGE_PIN P3  IOSTANDARD LVCMOS33 } [get_ports {led[12]}]
set_property -dict { PACKAGE_PIN N3  IOSTANDARD LVCMOS33 } [get_ports {led[13]}]
set_property -dict { PACKAGE_PIN P1  IOSTANDARD LVCMOS33 } [get_ports {led[14]}]
set_property -dict { PACKAGE_PIN L1  IOSTANDARD LVCMOS33 } [get_ports {led[15]}]

## ---------------- reset button (btnC) ----------------
set_property -dict { PACKAGE_PIN U18 IOSTANDARD LVCMOS33 } [get_ports btnC]

## ---------------- slide switches ----------------
set_property -dict { PACKAGE_PIN V17 IOSTANDARD LVCMOS33 } [get_ports {sw[0]}]
set_property -dict { PACKAGE_PIN V16 IOSTANDARD LVCMOS33 } [get_ports {sw[1]}]
set_property -dict { PACKAGE_PIN W16 IOSTANDARD LVCMOS33 } [get_ports {sw[2]}]
set_property -dict { PACKAGE_PIN W17 IOSTANDARD LVCMOS33 } [get_ports {sw[3]}]
set_property -dict { PACKAGE_PIN W15 IOSTANDARD LVCMOS33 } [get_ports {sw[4]}]
set_property -dict { PACKAGE_PIN V15 IOSTANDARD LVCMOS33 } [get_ports {sw[5]}]
set_property -dict { PACKAGE_PIN W14 IOSTANDARD LVCMOS33 } [get_ports {sw[6]}]
set_property -dict { PACKAGE_PIN W13 IOSTANDARD LVCMOS33 } [get_ports {sw[7]}]
set_property -dict { PACKAGE_PIN V2  IOSTANDARD LVCMOS33 } [get_ports {sw[8]}]
set_property -dict { PACKAGE_PIN T3  IOSTANDARD LVCMOS33 } [get_ports {sw[9]}]
set_property -dict { PACKAGE_PIN T2  IOSTANDARD LVCMOS33 } [get_ports {sw[10]}]
set_property -dict { PACKAGE_PIN R3  IOSTANDARD LVCMOS33 } [get_ports {sw[11]}]
set_property -dict { PACKAGE_PIN W2  IOSTANDARD LVCMOS33 } [get_ports {sw[12]}]
set_property -dict { PACKAGE_PIN U1  IOSTANDARD LVCMOS33 } [get_ports {sw[13]}]
set_property -dict { PACKAGE_PIN T1  IOSTANDARD LVCMOS33 } [get_ports {sw[14]}]
set_property -dict { PACKAGE_PIN R2  IOSTANDARD LVCMOS33 } [get_ports {sw[15]}]

## switches are debounced/synchronised in rtl/gpio/gpio.v; do not time them.
set_false_path -from [get_ports {sw[*]}]

## ---------------- push buttons (btnU/L/R/D; btnC above is the reset) ----------------
set_property -dict { PACKAGE_PIN T18 IOSTANDARD LVCMOS33 } [get_ports btnU]
set_property -dict { PACKAGE_PIN W19 IOSTANDARD LVCMOS33 } [get_ports btnL]
set_property -dict { PACKAGE_PIN T17 IOSTANDARD LVCMOS33 } [get_ports btnR]
set_property -dict { PACKAGE_PIN U17 IOSTANDARD LVCMOS33 } [get_ports btnD]

## mechanical buttons, debounced/synchronised in rtl/gpio/gpio.v; do not time them.
set_false_path -from [get_ports {btnU btnL btnR btnD}]

## ---------------- 7-segment display ----------------
## Common-anode multiplexed panel: the 8 segment pins are shared cathodes
## (active low) and each digit has its own anode, driven on the Basys 3
## through PNP transistors (active low). Only one anode is asserted at a
## time -- rtl/seg7/seg7.v scans the four digits at 1 ms each.
set_property -dict { PACKAGE_PIN W7  IOSTANDARD LVCMOS33 } [get_ports {seg_n[0]}]
set_property -dict { PACKAGE_PIN W6  IOSTANDARD LVCMOS33 } [get_ports {seg_n[1]}]
set_property -dict { PACKAGE_PIN U8  IOSTANDARD LVCMOS33 } [get_ports {seg_n[2]}]
set_property -dict { PACKAGE_PIN V8  IOSTANDARD LVCMOS33 } [get_ports {seg_n[3]}]
set_property -dict { PACKAGE_PIN U5  IOSTANDARD LVCMOS33 } [get_ports {seg_n[4]}]
set_property -dict { PACKAGE_PIN V5  IOSTANDARD LVCMOS33 } [get_ports {seg_n[5]}]
set_property -dict { PACKAGE_PIN U7  IOSTANDARD LVCMOS33 } [get_ports {seg_n[6]}]
set_property -dict { PACKAGE_PIN V7  IOSTANDARD LVCMOS33 } [get_ports {seg_n[7]}]
set_property -dict { PACKAGE_PIN U2  IOSTANDARD LVCMOS33 } [get_ports {an_n[0]}]
set_property -dict { PACKAGE_PIN U4  IOSTANDARD LVCMOS33 } [get_ports {an_n[1]}]
set_property -dict { PACKAGE_PIN V4  IOSTANDARD LVCMOS33 } [get_ports {an_n[2]}]
set_property -dict { PACKAGE_PIN W4  IOSTANDARD LVCMOS33 } [get_ports {an_n[3]}]

## ---------------- SPI master (Pmod JA) ----------------
## rtl/spi/spi_master.v, decoded at SPI_BASE (rtl/soc/soc.v). Bottom row of JA only,
## in the Digilent Pmod SPI / Type 2A order (~CS, MOSI, MISO, SCK); the top
## row (JA[4:7], pins 7-10) is left free for a future second device. Pin
## letters below are JA1/JA2/JA3/JA4 from Digilent's Basys-3-Master.xdc --
## cross-check against that file/the board reference manual before relying
## on real hardware, the same way every other block in this file was sourced.
set_property -dict { PACKAGE_PIN J1  IOSTANDARD LVCMOS33 } [get_ports spi_cs_n]
set_property -dict { PACKAGE_PIN L2  IOSTANDARD LVCMOS33 } [get_ports spi_mosi]
set_property -dict { PACKAGE_PIN J2  IOSTANDARD LVCMOS33 } [get_ports spi_miso]
set_property -dict { PACKAGE_PIN G2  IOSTANDARD LVCMOS33 } [get_ports spi_sck]

## Top row (JA7/JA8): rtl/gpio/gpio.v's JA_GPIO instance, plain GPIO for an
## attached display's DC/RST (e.g. ST7789) -- not part of the SPI protocol
## itself, just riding on the same header. JA9/JA10 (pins 9/10) are left
## free.
set_property -dict { PACKAGE_PIN H1  IOSTANDARD LVCMOS33 } [get_ports ja_gpio_dc]
set_property -dict { PACKAGE_PIN K2  IOSTANDARD LVCMOS33 } [get_ports ja_gpio_rst]

## ---------------- SPI master #2 (Pmod JB) ----------------
## Second, independent instance of rtl/spi/spi_master.v, decoded at SPI1_BASE
## (rtl/soc/soc.v). Same layout as JA above: bottom row in Digilent Pmod SPI /
## Type 2A order (~CS, MOSI, MISO, SCK). Pin letters below are JB1/JB2/JB3/
## JB4 from Digilent's Basys-3-Master.xdc -- cross-check against that
## file/the board reference manual before relying on real hardware, same
## as JA above.
set_property -dict { PACKAGE_PIN A14 IOSTANDARD LVCMOS33 } [get_ports spi1_cs_n]
set_property -dict { PACKAGE_PIN A16 IOSTANDARD LVCMOS33 } [get_ports spi1_mosi]
set_property -dict { PACKAGE_PIN B15 IOSTANDARD LVCMOS33 } [get_ports spi1_miso]
set_property -dict { PACKAGE_PIN B16 IOSTANDARD LVCMOS33 } [get_ports spi1_sck]

## ---------------- I2C master (Pmod JB top row) ----------------
## rtl/i2c/i2c_master.v, decoded at I2C_BASE (rtl/soc/soc.v). Top row of JB only
## (pins 7/8) -- never JB1-JB6 (pins 1-6), which SPI1 above already owns.
## True open-drain, both pins need an external pull-up (not provided on
## the Basys 3 board itself -- an external Pmod/breakout with its own
## pull-ups, or a device module that includes them, is required). Pin
## letters below are JB7/JB8 from Digilent's Basys-3-Master.xdc -- same
## cross-check caveat as JA/JB above. JB9/JB10 (pins 9/10) are left free.
set_property -dict { PACKAGE_PIN A15 IOSTANDARD LVCMOS33 PULLUP true } [get_ports i2c_scl]
set_property -dict { PACKAGE_PIN A17 IOSTANDARD LVCMOS33 PULLUP true } [get_ports i2c_sda]

## ---------------- USB-UART ----------------
set_property -dict { PACKAGE_PIN B18 IOSTANDARD LVCMOS33 } [get_ports RsRx]
set_property -dict { PACKAGE_PIN A18 IOSTANDARD LVCMOS33 } [get_ports RsTx]

## ---------------- Quad-SPI flash ----------------
## CCLK is deliberately absent: it cannot be placed on 7-series and is driven
## through the STARTUPE2 primitive in board/basys3/top.v instead.
set_property -dict { PACKAGE_PIN D18 IOSTANDARD LVCMOS33 } [get_ports {QspiDB[0]}]
set_property -dict { PACKAGE_PIN D19 IOSTANDARD LVCMOS33 } [get_ports {QspiDB[1]}]
set_property -dict { PACKAGE_PIN G18 IOSTANDARD LVCMOS33 } [get_ports {QspiDB[2]}]
set_property -dict { PACKAGE_PIN F18 IOSTANDARD LVCMOS33 } [get_ports {QspiDB[3]}]
set_property -dict { PACKAGE_PIN K19 IOSTANDARD LVCMOS33 } [get_ports QspiCSn]

## btnC is a mechanical button resynchronised in top.v; do not time it.
set_false_path -from [get_ports btnC]

## ---------------- configuration ----------------
## These govern how the FPGA loads its own bitstream from flash, and are
## independent of the single-lane reads the SoC issues at runtime.
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property CFGBVS VCCO [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 33 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLNONE [current_design]
