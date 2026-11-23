# External-chip drivers reached over this SoC's own on-chip peripherals
# (fw/sdk/hal/), one subdirectory per device -- an SPI display (st7789/),
# an I2C DAC (mcp4725/), a 4-digit 7-segment display (seg7/,
# the font on top of the raw scanner) and an SD card over SPI (sdspi/,
# which also owns the FatFs glue it needs: diskio.c/ffconf.h). vendor/
# holds FatFs itself (fw/devices/vendor/fatfs/, unmodified upstream,
# same convention as rtl/vendor/ and sim/vendor/) -- it lives here rather
# than under sdk/ because the only thing that ever needs it is sdspi's
# disk I/O glue, not the CPU/SoC platform itself.
#
# Kept out of fw/sdk/ entirely on purpose: sdk/ is the CPU/SoC platform
# (core, picorv_soc, hal) and has no idea what, if anything, is plugged
# into its Pmods -- these are board-level peripherals riding on top of
# that platform, not part of it.
#
# picorv-devices-headers is the include-only half (same INTERFACE split as
# picorv-sdk-headers); it also carries vendor/fatfs/ so ff.h/diskio.h are on
# the path anywhere ffconf.h already is, with nothing extra for a caller to
# add.
# picorv-devices is the compiled half, for the drivers that have a .c.
# ff.c/diskio.c are NOT part of it -- FatFs is a much heavier dependency
# only some programs want, so each adds them as explicit SOURCES instead
# (see fw/examples/slideshow/CMakeLists.txt).
#
# Both require picorv-sdk-headers (spi.h/gpio_out.h/i2c.h etc. from
# hal/), so fw/CMakeLists.txt add_subdirectory()s sdk/ before this
# directory.

add_library(picorv-devices-headers INTERFACE)
target_include_directories(picorv-devices-headers INTERFACE
    st7789 mcp4725 sdspi seg7 vendor/fatfs)
target_link_libraries(picorv-devices-headers INTERFACE picorv-sdk-headers)

add_library(picorv-devices OBJECT st7789/st7789.c sdspi/sdspi.c seg7/seg7_display.c mcp4725/mcp4725.c)
target_link_libraries(picorv-devices PUBLIC picorv-devices-headers)
