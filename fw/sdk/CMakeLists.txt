# The SoC platform, split by who actually needs what -- so fw/boot/ can take
# just the driver objects instead of recompiling them (the drivers have no
# compile-time knobs: uart_init()/uart_getc()/seg7_hex()/seg7_dp() are
# static inline in their headers, resolved per translation unit, so the
# compiled uart.o/seg7.o are correct for every caller). Both OBJECT
# libraries, not archives -- the CPU reaches
# _irq_stub by address, never by symbol, so an archive could silently leave
# out the object that holds it.
#
# picorv-sdk-headers is a separate INTERFACE library carrying just the
# include dirs, so a target can take headers without any compiled objects
# at all.

add_library(picorv-sdk-headers INTERFACE)
target_include_directories(picorv-sdk-headers INTERFACE
    core picorv_soc/include hal)

# hal/ = on-chip peripheral drivers, one per block decoded in rtl/soc.v
# (register-level, nothing beyond the SoC's own bus) -- this is the whole
# platform's idea of "hardware", with no notion of what, if anything, is
# plugged into a Pmod. Drivers for external chips (an SPI display, an I2C
# DAC, an SD card) live one level up in fw/devices/ instead, linked only
# by the examples that actually use one. Linked directly by fw/boot/ and,
# via picorv-sdk, by every fw/examples/<name> program.
add_library(picorv-sdk-drivers OBJECT hal/uart.c hal/seg7.c)
target_link_libraries(picorv-sdk-drivers PUBLIC picorv-sdk-headers)

# The app-layout SoC glue: reset entry/vector table, IRQ dispatch,
# SystemInit. fw/boot/ has its own startup_boot.S/layout and never links
# this -- it doesn't have the app's IRQ handlers to dispatch to.
add_library(picorv-sdk-startup OBJECT
    picorv_soc/source/startup_picorv_soc.S
    picorv_soc/source/irq_picorv_soc.c
    picorv_soc/source/system_picorv_soc.c)
target_link_libraries(picorv-sdk-startup PUBLIC picorv-sdk-headers)

# newlib-nano syscall stubs (_sbrk/_write) for programs that opt into LIBC
# (picorv_executable()'s LIBC flag) -- kept out of picorv-sdk-startup/the
# picorv-sdk aggregate below so every other program stays freestanding by
# default; picorv_executable() adds this object only when LIBC is passed.
add_library(picorv-sdk-libc OBJECT picorv_soc/source/syscalls.c)
target_link_libraries(picorv-sdk-libc PUBLIC picorv-sdk-headers)

# The full platform, for fw/examples/<name> programs: an INTERFACE
# aggregate of both object libraries. target_link_libraries() on an
# INTERFACE library does NOT relay another target's compiled objects two
# hops down to whoever links picorv-sdk -- only real (STATIC/SHARED/EXE)
# targets pick those up -- so the objects are added explicitly as
# INTERFACE_SOURCES via $<TARGET_OBJECTS:...>, which does propagate through
# any number of hops and still orders the build correctly.
add_library(picorv-sdk INTERFACE)
target_sources(picorv-sdk INTERFACE
    $<TARGET_OBJECTS:picorv-sdk-startup> $<TARGET_OBJECTS:picorv-sdk-drivers>)
target_link_libraries(picorv-sdk INTERFACE picorv-sdk-headers)
