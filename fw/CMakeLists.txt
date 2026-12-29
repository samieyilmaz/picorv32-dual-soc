# Firmware build for the PicoRV32 execute-in-place SoC. Sources are split so any
# number of programs share one platform, each directory owning its own CMake
# target(s):
#
#   sdk/       the reusable CPU/SoC platform, entirely self-contained: CPU
#              headers, SoC startup/vectors/SystemInit, linker script,
#              on-chip peripheral drivers (hal/, compiled once into the
#              picorv-sdk target), picorv-sdk-toolchain.cmake, and
#              picorv-sdk.cmake -- everything an external project needs
#              sits together in this one directory (see
#              sdk/cmake/picorv-sdk.cmake's header comment)
#   devices/   drivers for external chips wired to a Pmod (an SPI display,
#              an I2C DAC, an SD card over SPI) and the font for the board's
#              own 7-segment display -- board-level peripherals
#              riding on top of sdk/, not part of the CPU/SoC platform
#              itself, so sdk/ stays usable with nothing plugged in at all.
#              Linked only by the examples that use one (picorv-devices).
#   examples/  one program per directory; each examples/<name>/ has its own
#              CMakeLists.txt building app_<name>
#   boot/      the trampoline boot ROM image (the ISP protocol itself is
#              rtl/boot/bootfsm.v's; see docs/boot-fsm-design.md)
#   dualcore/  the two-core programs (make simdual)
#   bench/     CoreMark and Dhrystone; built by bench/build.sh, not by CMake
#
# The actual build-a-program-and-turn-it-into-images recipe
# (picorv_executable()/picorv_image()) lives in sdk/cmake/picorv-sdk.cmake, not
# here. boot/, dualcore/ and examples/ include() it themselves, same as an external
# consumer would -- this file only holds what's genuinely specific to *our*
# build: the five subdirectories and the convenience target the outer
# Makefile drives.
#
# Build into a directory of your choosing; all images (elf/bin/hex/dis) land
# in the build directory root so the top-level Makefile's consumers -- the
# simulation tests and tools/isp.py -- find them at exactly the
# paths they already expect:
#
#   cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/cmake/picorv-sdk-toolchain.cmake
#   cmake --build build/fw --target firmware   # payload + apps + ROM image
#
# The top-level Makefile runs exactly these commands, passing APP and
# FLASH_OFFSET through as -D's (FLASH_OFFSET's default lives there;
# picorv-sdk.cmake falls back to 0x200000 if nobody sets it).

cmake_minimum_required(VERSION 3.20)

project(picorv_fw LANGUAGES C ASM)

# ---- subdirectory targets ----------------------------------------------------
#
# sdk first: examples/, boot/ and dualcore/ link against picorv-sdk-headers/
# picorv-sdk that it defines, and devices/ (next) needs picorv-sdk-headers
# too (hal/'s spi.h/gpio.h/i2c.h). devices/ before examples/: the
# examples that use a device link picorv-devices.
add_subdirectory(sdk)
add_subdirectory(devices)
add_subdirectory(examples)
add_subdirectory(boot)
add_subdirectory(dualcore)

# ---- convenience targets (what the outer Makefile drives) -------------------

add_custom_target(firmware DEPENDS examples trampoline_image
    dualcore_image dualcore_stop_image dualcore_own_image dualcore_sync_image
    dualcore_dma_image)
