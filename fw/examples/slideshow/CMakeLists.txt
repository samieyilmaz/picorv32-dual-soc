# slideshow: reads img0.raw..img9.raw (240x240 RGB565 raw, one FAT32 SD
# card over SPI1/Pmod JB via FatFs -- fw/devices/vendor/fatfs/, R0.16,
# unmodified) and streams each straight to the ST7789 panel on SPI/Pmod JA
# (fw/devices/st7789/st7789.h). FatFs's own per-project config and disk I/O
# glue (ffconf.h/diskio.c) live in fw/devices/sdspi/ -- see ffconf.h's file
# header for why.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds this example alone. Nested inside fw/'s own build (the normal
# case, via fw/examples/CMakeLists.txt's add_subdirectory()), the
# project() and add_subdirectory(sdk) below are skipped/guarded since
# fw/CMakeLists.txt already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(slideshow LANGUAGES C ASM)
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
# LIBC flag always links newlib-nano now (no full-newlib fallback -- see
# its own comment for why: that fallback's memcmp() was caught hanging
# permanently on real hardware on a misaligned pointer, which nano's
# plain byte-loop implementation doesn't have).
picorv_executable(app_slideshow
    SOURCES main.c "${PICORV_DEVICES_PATH}/sdspi/diskio.c" "${PICORV_DEVICES_PATH}/vendor/fatfs/ff.c"
    LIBS picorv-sdk picorv-devices LIBC OUTPUT_NAME slideshow)

# ff.c's own #include "ffconf.h"/"diskio.h" and main.c's #include "ff.h"
# need FatFs's vendored headers (fw/devices/vendor/fatfs/) on the search
# path -- already there via picorv-devices-headers, so nothing extra is
# needed for it.

picorv_image(slideshow "$<TARGET_FILE:app_slideshow>" app_slideshow byte)
