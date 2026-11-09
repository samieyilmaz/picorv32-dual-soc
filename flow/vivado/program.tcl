# Program the Basys 3 onboard Quad-SPI flash with build/top.mcs.
# Set jumper JP1 to QSPI so the FPGA boots from flash after PROG.

set root   [file normalize [file join [file dirname [info script]] .. ..]]
set outdir $root/build

open_hw_manager
connect_hw_server
open_hw_target
current_hw_device [lindex [get_hw_devices xc7a35t_0] 0]

# Board revisions ship different flash devices -- resolve the part rather than
# hardcoding it. Print the candidates if the expected one is not present.
# Basys 3 Rev D carries a Macronix MX25L3233F. Vivado has no entry under that
# name -- it is folded into the mx25l3273f entry as a MEM_DEVICE_ALIAS (see
# data/xicom/xicom_cfgmem_part_table.csv), so this is the part to select.
# Older revisions shipped a Spansion S25FL032P (s25fl032p-spi-x1_x2_x4).
set want mx25l3273f-spi-x1_x2_x4
set parts [get_cfgmem_parts $want]
if {[llength $parts] == 0} {
    puts "ERROR: cfgmem part '$want' not found. Available 32Mb SPI parts:"
    foreach p [get_cfgmem_parts] { puts "  $p" }
    exit 1
}

create_hw_cfgmem -hw_device [current_hw_device] -mem_dev [lindex $parts 0]
set cfgmem [get_property PROGRAM.HW_CFGMEM [current_hw_device]]

set_property PROGRAM.FILES        [list $outdir/top.mcs] $cfgmem
set_property PROGRAM.ADDRESS_RANGE {use_file}            $cfgmem
set_property PROGRAM.ERASE         1                     $cfgmem
set_property PROGRAM.CFG_PROGRAM   1                     $cfgmem
set_property PROGRAM.VERIFY        1                     $cfgmem
set_property PROGRAM.BLANK_CHECK   0                     $cfgmem

# The FPGA must first be loaded with the indirect programming bitstream -- the
# JTAG-to-SPI bridge that actually drives the flash. program_hw_cfgmem does NOT
# do this for you: called on its own it never reaches the flash, and reports the
# resulting silence as "Failure to set flash parameters", which reads like a
# wrong-part error and is not. This is the sequence the IDE runs.
set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgmem
create_hw_bitstream -hw_device [current_hw_device] \
    [get_property PROGRAM.HW_CFGMEM_BITFILE [current_hw_device]]
program_hw_devices [current_hw_device]
refresh_hw_device [current_hw_device]

program_hw_cfgmem -hw_cfgmem $cfgmem
puts "flash programmed -- set JP1 to QSPI and press PROG"
close_hw_manager
