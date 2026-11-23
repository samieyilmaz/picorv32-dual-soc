# audio_dac: streams a raw 12-bit/11.025kHz mono PCM file off a FAT32 SD
# card (FatFs over SPI1, Pmod JB bottom row) to an MCP4725 I2C DAC (Pmod
# JB top row) at 400 kHz I2C fast mode. FatFs's own per-project config and
# disk I/O glue (ffconf.h/diskio.c) live in fw/devices/sdspi/ -- see
# ffconf.h's file header for why.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal
# case, via fw/examples/CMakeLists.txt's add_subdirectory()), the
# project() and add_subdirectory(sdk) below are skipped/guarded since
# fw/CMakeLists.txt already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(audio_dac LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/cmake/picorv-sdk.cmake")

set(PICORV_DEVICES_PATH "${CMAKE_CURRENT_LIST_DIR}/../../devices" CACHE PATH
    "Location of the picorv device drivers (fw/devices)")
if(NOT TARGET picorv-devices)
  add_subdirectory("${PICORV_DEVICES_PATH}" "${CMAKE_BINARY_DIR}/devices")
endif()

# LIBC: ff.c calls memcpy()/memset()/memcmp()/strchr()/strlen() (a generic
# filesystem library, not written for a freestanding target). picorv-sdk.cmake's
# LIBC flag always links newlib-nano now (no full-newlib fallback -- that
# fallback's memcmp() was caught hanging permanently on real hardware on a
# misaligned pointer, which nano's plain byte-loop implementation doesn't
# have -- see picorv-sdk.cmake's own LIBC comment for the full story).
picorv_executable(app_audio_dac
    SOURCES main.c "${PICORV_DEVICES_PATH}/sdspi/diskio.c" "${PICORV_DEVICES_PATH}/vendor/fatfs/ff.c"
    LIBS picorv-sdk picorv-devices LIBC OUTPUT_NAME audio_dac)

# ff.c's own #include "ffconf.h"/"diskio.h" and main.c's #include "ff.h"
# need FatFs's vendored headers (fw/devices/vendor/fatfs/) on the search
# path -- already there via picorv-devices-headers, so nothing extra is
# needed for it.

picorv_image(audio_dac "$<TARGET_FILE:app_audio_dac>" app_audio_dac byte)
