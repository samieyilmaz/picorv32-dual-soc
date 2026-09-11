# Non-project synthesis / implementation / bitstream for the Basys 3 SoC.
#   vivado -mode batch -source scripts/build.tcl

set root   [file normalize [file join [file dirname [info script]] ..]]
set part   xc7a35tcpg236-1
set outdir $root/build

file mkdir $outdir

read_verilog [list \
    $root/rtl/vendor/picorv32.v   \
    $root/rtl/vendor/spimemio.v   \
    $root/rtl/vendor/simpleuart.v \
    $root/rtl/bram.v              \
    $root/rtl/flash_cache.v       \
    $root/rtl/gpio_in.v           \
    $root/rtl/soc.v               \
    $root/rtl/top.v               ]

read_xdc $root/xdc/basys3.xdc

synth_design -top top -part $part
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
