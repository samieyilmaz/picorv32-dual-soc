# dualslide: the slideshow split across the two cores (see main.c's header):
# core 0 reads img0.raw..img9.raw from the SD card (SPI1/Pmod JB, FatFs) into
# shared buffers, core 1 streams them to the ST7789 on Pmod JA, so the next
# read overlaps the previous draw. Plus dualslide_synth, the same main.c built
# with -DDUALSLIDE_SYNTH: core 0 makes up the frames from a known pattern
# instead of reading FatFs, so `make simdual` (sim/tb_dual.v, +MODE=4) can
# check the whole hand-off path against the bytes on the display's SPI wires
# -- there is no SD card in simulation.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal
# case, via fw/examples/CMakeLists.txt's add_subdirectory()), the
# project() and add_subdirectory(sdk) below are skipped/guarded since
# fw/CMakeLists.txt already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(dualslide LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/picorv-sdk.cmake")

set(PICORV_DEVICES_PATH "${CMAKE_CURRENT_LIST_DIR}/../../devices" CACHE PATH
    "Location of the picorv device drivers (fw/devices)")
if(NOT TARGET picorv-devices)
  add_subdirectory("${PICORV_DEVICES_PATH}" "${CMAKE_BINARY_DIR}/devices")
endif()

# LIBC: ff.c needs memcpy()/memset()/memcmp()/strchr()/strlen() -- see
# fw/examples/slideshow/CMakeLists.txt for the full reasoning (newlib-nano
# only, no fallback).
picorv_executable(app_dualslide
    SOURCES main.c "${PICORV_DEVICES_PATH}/sdspi/diskio.c" "${PICORV_DEVICES_PATH}/vendor/fatfs/ff.c"
    LIBS picorv-sdk picorv-devices LIBC OUTPUT_NAME dualslide)
picorv_image(dualslide "$<TARGET_FILE:app_dualslide>" app_dualslide byte)

# The synthetic variant has no FatFs and so needs no LIBC.
# The profiling image: the same program with per-side cycle counters and one
# extra UART line per frame (DUALSLIDE_PROFILE in main.c).
picorv_executable(app_dualslide_prof
    SOURCES main.c "${PICORV_DEVICES_PATH}/sdspi/diskio.c" "${PICORV_DEVICES_PATH}/vendor/fatfs/ff.c"
    LIBS picorv-sdk picorv-devices LIBC DEFS DUALSLIDE_PROFILE OUTPUT_NAME dualslide_prof)
picorv_image(dualslide_prof "$<TARGET_FILE:app_dualslide_prof>" app_dualslide_prof byte)

picorv_executable(app_dualslide_synth
    SOURCES main.c
    LIBS picorv-sdk picorv-devices DEFS DUALSLIDE_SYNTH OUTPUT_NAME dualslide_synth)
picorv_image(dualslide_synth "$<TARGET_FILE:app_dualslide_synth>" app_dualslide_synth byte)
