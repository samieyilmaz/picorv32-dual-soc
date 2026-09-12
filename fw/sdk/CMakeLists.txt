# The SoC platform, split by who actually needs what -- so fw/boot/ can take
# just the driver object instead of recompiling it (drivers/uart.c has no
# compile-time knobs: uart_init()/uart_getc() are static inline in the
# header, resolved per translation unit, so one compiled uart.o is correct
# for every caller). Both OBJECT libraries, not archives -- the CPU reaches
# _irq_stub by address, never by symbol, so an archive could silently leave
# out the object that holds it.
#
# picorv-sdk-headers is a separate INTERFACE library carrying just the
# include dirs, so a target can take headers without any compiled objects
# at all.

add_library(picorv-sdk-headers INTERFACE)
target_include_directories(picorv-sdk-headers INTERFACE
    core picorv_soc/include drivers)

# Peripheral drivers -- linked directly by fw/boot/ and, via picorv-sdk, by
# every fw/examples/<name> program.
add_library(picorv-sdk-drivers OBJECT drivers/uart.c)
target_link_libraries(picorv-sdk-drivers PUBLIC picorv-sdk-headers)

# The app-layout SoC glue: reset entry/vector table, IRQ dispatch,
# SystemInit. fw/boot/ has its own startup_boot.S/layout and never links
# this -- it doesn't have the app's IRQ handlers to dispatch to.
add_library(picorv-sdk-startup OBJECT
    picorv_soc/source/startup_picorv_soc.S
    picorv_soc/source/irq_picorv_soc.c
    picorv_soc/source/system_picorv_soc.c)
target_link_libraries(picorv-sdk-startup PUBLIC picorv-sdk-headers)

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
