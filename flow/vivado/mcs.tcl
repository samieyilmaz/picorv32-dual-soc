# Pack the bitstream ALONE into a flash image.
#
# The app payload is deliberately NOT part of this file and never will be:
# firmware reaches the flash only through the bootloader over UART
# ("make isp"), never over JTAG. JTAG carries exactly one thing -- the
# bitstream (boot ROM included, since it is synthesised into BRAM). A
# freshly programmed board therefore boots into the programmer (LD14
# blinking, erased app region) and gets its app from "make isp".
#
# Side effect worth knowing: because this image covers only the bitstream's
# own address range (well below the +2 MB app region), reprogramming over
# JTAG leaves an already-uploaded app in place.

set root   [file normalize [file join [file dirname [info script]] .. ..]]
set outdir $root/build

write_cfgmem -format mcs -interface spix4 -size 4 \
    -loadbit "up 0x00000000 $outdir/top.bit" \
    -force -file $outdir/top.mcs

puts "wrote $outdir/top.mcs  (bitstream only -- the app is uploaded with 'make isp')"
