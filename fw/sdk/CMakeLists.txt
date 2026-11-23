# The SoC platform, split by who actually needs what -- so fw/boot/ can take
# just the driver objects instead of recompiling them (the drivers have no
# compile-time knobs a caller could set per program, so the compiled
# objects are correct for every caller). Both OBJECT
# libraries, not archives -- the CPU reaches
# _irq_stub by address, never by symbol, so an archive could silently leave
# out the object that holds it.
#
# picorv-sdk-headers is a separate INTERFACE library carrying just the
# include dirs, so a target can take headers without any compiled objects
# at all.

add_library(picorv-sdk-headers INTERFACE)
target_include_directories(picorv-sdk-headers INTERFACE
    ${CMAKE_CURRENT_SOURCE_DIR})

# hal/ = on-chip peripheral drivers, one per block decoded in rtl/soc.v
# (register-level, nothing beyond the SoC's own bus) -- this is the whole
# platform's idea of "hardware", with no notion of what, if anything, is
# plugged into a Pmod. Drivers for external chips (an SPI display, an I2C
# DAC, an SD card) live one level up in fw/devices/ instead, linked only
# by the examples that actually use one. Linked directly by fw/boot/ and,
# via picorv-sdk, by every fw/examples/<name> program.
#
# One subdirectory per driver (hal/<name>/<name>.h + .c); a header is
# included as "<name>/<name>.h" (hal/ is on the include path). Headers
# declare only; every implementation is in the .c, so the objects are
# built once here and --gc-sections drops what a program never calls.
add_library(picorv-sdk-drivers OBJECT
    hal/delay/delay.c
    hal/dma/dma.c
    hal/gpio_in/gpio_in.c
    hal/gpio_out/gpio_out.c
    hal/i2c/i2c.c
    hal/ipc/ipc.c
    hal/seg7/seg7.c
    hal/spi/spi.c
    hal/uart/uart.c)
target_link_libraries(picorv-sdk-drivers PUBLIC picorv-sdk-headers)

# The app-layout SoC glue: reset entry/vector table, IRQ dispatch,
# SystemInit. fw/boot/ has its own trampoline.S/layout and never links
# this -- it doesn't have the app's IRQ handlers to dispatch to.
add_library(picorv-sdk-startup OBJECT
    picorv_soc/startup/startup.S
    picorv_soc/irq/irq.c
    picorv_soc/system/system.c)
target_link_libraries(picorv-sdk-startup PUBLIC picorv-sdk-headers)

# newlib-nano syscall stubs (_sbrk/_write) for programs that opt into LIBC
# (picorv_executable()'s LIBC flag) -- kept out of picorv-sdk-startup/the
# picorv-sdk aggregate below so every other program stays freestanding by
# default; picorv_executable() adds this object only when LIBC is passed.
add_library(picorv-sdk-libc OBJECT picorv_soc/syscalls/syscalls.c)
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
