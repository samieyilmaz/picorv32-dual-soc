# Non-project synthesis / implementation / bitstream for the Basys 3 SoC.
#   vivado -mode batch -source flow/vivado/build.tcl

set root   [file normalize [file join [file dirname [info script]] .. ..]]
set part   xc7a35tcpg236-1
set outdir $root/build

file mkdir $outdir

read_verilog [list \
    $root/rtl/vendor/picorv32.v          \
    $root/rtl/vendor/spimemio.v          \
    $root/rtl/vendor/simpleuart.v        \
    $root/rtl/mem/bram.v          \
    $root/rtl/soc/bootrom.v         \
    $root/rtl/flash/flash_cache.v \
    $root/rtl/bus/arb_flash.v       \
    $root/rtl/bus/arb2.v          \
    $root/rtl/bus/arb3.v            \
    $root/rtl/dma/dma.v           \
    $root/rtl/soc/ipc.v             \
    $root/rtl/gpio/gpio.v         \
    $root/rtl/soc/busfault.v        \
    $root/rtl/seg7/seg7.v         \
    $root/rtl/spi/spi_master.v    \
    $root/rtl/i2c/i2c_master.v    \
    $root/rtl/soc/tile.v            \
    $root/rtl/boot/bootfsm.v      \
    $root/rtl/soc/soc.v             \
    $root/board/basys3/top.v    ]

read_xdc $root/board/basys3/basys3.xdc

# BOOTROM_INIT is a string generic -- Vivado infers the string type on its own
# from a plain NAME=value; adding literal quote characters around the path
# here would put them IN the string and break $readmemh in synthesis.
# The image is the trampoline ROM (fw/boot/trampoline.S): the ISP protocol
# itself lives in rtl/boot/bootfsm.v (docs/boot-fsm-design.md).
set bootrom_hex $outdir/fw/trampoline.hex
if {![file exists $bootrom_hex]} {
    puts "ERROR: $bootrom_hex not found -- run 'make trampoline_image' first"
    exit 1
}

synth_design -top top -part $part -generic BOOTROM_INIT=$bootrom_hex
write_checkpoint -force $outdir/post_synth.dcp
report_utilization -file $outdir/utilization_synth.rpt

opt_design
place_design
phys_opt_design
route_design

write_checkpoint -force $outdir/post_route.dcp
report_utilization      -file $outdir/utilization.rpt
report_timing_summary   -file $outdir/timing.rpt
report_drc              -file $outdir/drc.rpt

write_bitstream -force $outdir/top.bit

# Fail the build loudly rather than shipping a bitstream that misses timing.
set wns [get_property SLACK [get_timing_paths -delay_type max]]
set whs [get_property SLACK [get_timing_paths -delay_type min]]
puts "=========================================="
puts "  WNS = $wns ns    WHS = $whs ns"
if {$wns < 0 || $whs < 0} {
    puts "  TIMING NOT MET"
    puts "=========================================="
    exit 1
}
puts "  timing met"
puts "=========================================="
