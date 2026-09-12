# Firmware build for the PicoRV32 boot-to-BRAM SoC. Sources are split so any
# number of programs share one platform, each directory owning its own CMake
# target(s):
#
#   sdk/       the reusable platform, entirely self-contained: CPU headers,
#              SoC startup/vectors/SystemInit, linker script, drivers
#              (compiled once into the picorv-sdk target), picorv-sdk-
#              toolchain.cmake, and picorv-sdk.cmake -- everything an
#              external project needs sits together in this one directory
#              (see sdk/picorv-sdk.cmake's header comment)
#   boot/      the UART ISP bootloader, built from its own sources
#   examples/  programs; every *.c in examples/<name>/ is linked in and
#              built as app_<name> -- adding a program needs no CMake line
#
# The actual build-a-program-and-turn-it-into-images recipe
# (picorv_executable()/picorv_image()) lives in sdk/picorv-sdk.cmake, not
# here. boot/ and examples/ include() it themselves, same as an external
# consumer would -- this file only holds what's genuinely specific to *our*
# build: tunables, the three subdirectories, and the convenience/check
# targets the outer Makefile drives.
#
# Build into a directory of your choosing; all images (elf/bin/hex/dis) land
# in the build directory root so the top-level Makefile's consumers -- the
# xsim tests, scripts/mcs.tcl and scripts/isp.py -- find them at exactly the
# paths they already expect:
#
#   cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/picorv-sdk-toolchain.cmake
#   cmake --build build/fw --target firmware   # payload + apps + bootloader
#   cmake --build build/fw --target sim        # shrunken firmware + bootloader
#   cmake --build build/fw --target check      # hard-sync checks vs the RTL
#
# The outer Makefile (fw/build.mk) runs exactly these commands, passing
# APP and FLASH_OFFSET through.

cmake_minimum_required(VERSION 3.20)

project(picorv_fw LANGUAGES C ASM)

# ---- tunables ---------------------------------------------------------------
#
# FLASH_OFFSET's default must stay in lock-step with ../Makefile,
# ../rtl/soc.v's FLASH_PHYS_BASE, ../scripts/mcs.tcl and the FLASH origin in
# sdk/picorv_soc/linker/picorv_soc.ld -- the check-flash custom target
# verifies that mechanically, exactly as the old Makefile did.
set(FLASH_OFFSET "0x200000" CACHE STRING
    "Physical flash offset of the payload; must match the top-level Makefile")

# Which fw/examples/<name>/ program firmware.elf is copied from. "make mcs
# program APP=switches" flashes a different app without touching this file.
set(APP "blink" CACHE STRING "fw/examples/<name> whose elf firmware.elf copies")

# FLASH_PHYS_BASE goes into every bootloader (hardware and sim alike) from this
# FLASH_OFFSET instead of being restated in boot.c -- see its #ifndef fallback.
set(BOOT_DEFS FLASH_PHYS_BASE=${FLASH_OFFSET}u)
# Sim build: short wait window and frame-idle timeout, but the hardware's real
# 1 Mbaud divider. See the old Makefile's comments for the overrun reasoning.
set(BOOT_SIM_DEFS FLASH_PHYS_BASE=${FLASH_OFFSET}u
    UART_DIV_VAL=48u BOOT_WAIT_CYCLES=50000u FRAME_IDLE_CYCLES=20000u)
# App sim build: short tick and fast UART so the testbench shows transitions.
set(SIM_DEFS TICK_CYCLES=2000u UART_DIV_VAL=4u)

# Plain string of -I flags, used by the check-map custom target's compile.
set(INC "-I${CMAKE_CURRENT_SOURCE_DIR}/sdk/core \
-I${CMAKE_CURRENT_SOURCE_DIR}/sdk/picorv_soc/include \
-I${CMAKE_CURRENT_SOURCE_DIR}/sdk/drivers")

# ---- subdirectory targets ----------------------------------------------------
#
# sdk first: examples/ and boot/ both link against picorv-sdk-headers/
# picorv-sdk that it defines.
add_subdirectory(sdk)
add_subdirectory(examples)
add_subdirectory(boot)

# ---- convenience targets (what the outer Makefile drives) -------------------

add_custom_target(firmware DEPENDS firmware_image examples bootloader_image)
add_custom_target(sim DEPENDS firmware_sim_image bootloader_sim_image)

# ---- hard sync checks vs the RTL (ported from the old Makefile) -------------

add_custom_target(check-irq
    COMMAND bash "${CMAKE_CURRENT_SOURCE_DIR}/check.sh" irq "${CMAKE_BINARY_DIR}" "${CMAKE_NM}"
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    DEPENDS firmware bootloader
    COMMENT "check-irq: _irq_stub/Reset_Handler/_start vs rtl/soc.v PROGADDRs")
add_custom_target(check-flash
    COMMAND bash "${CMAKE_CURRENT_SOURCE_DIR}/check.sh" flash "${CMAKE_BINARY_DIR}"
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "check-flash: FLASH_OFFSET agreement across the repo")
add_custom_target(check-map
    COMMAND bash "${CMAKE_CURRENT_SOURCE_DIR}/check.sh" map "${CMAKE_BINARY_DIR}" "${CMAKE_C_COMPILER}" "${INC}" "${CMAKE_C_FLAGS}"
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "check-map: picorv_soc.h vs rtl/soc.v decode table")
add_custom_target(check DEPENDS check-irq check-flash check-map)
