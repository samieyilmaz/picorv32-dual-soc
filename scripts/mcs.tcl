# Pack the bitstream and the firmware payload into a single flash image.
#
# The payload offset MUST match the +2MB bias in rtl/soc.v (FLASH_PHYS_BASE)
# and the FLASH origin in fw/sdk/picorv_soc/linker/picorv_soc.ld --
# "cmake --build build/fw --target check-flash" enforces this mechanically, rather than leaving it
# to this comment. Override with: vivado -mode batch -source scripts/mcs.tcl -tclargs <offset>

set root   [file normalize [file join [file dirname [info script]] ..]]
set outdir $root/build

set offset 0x00200000
if {$argc > 0} { set offset [lindex $argv 0] }

write_cfgmem -format mcs -interface spix4 -size 4 \
    -loadbit  "up 0x00000000 $outdir/top.bit" \
    -loaddata "up $offset $root/build/fw/firmware.bin" \
    -force -file $outdir/top.mcs

puts "wrote $outdir/top.mcs  (payload at $offset)"
