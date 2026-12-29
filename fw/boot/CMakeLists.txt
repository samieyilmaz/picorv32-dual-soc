# The boot ROM image (docs/boot-fsm-design.md): the trampoline
# (fw/boot/trampoline.S) plus core 1's start-up stub, ~40 words, no C, no RAM,
# no startup file -- the whole bootloader-side firmware there is. The ISP
# wire protocol itself lives in rtl/boot/bootfsm.v; this directory builds only
# the ROM image the released core enters through.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../../sdk/cmake/picorv-sdk-toolchain.cmake`
# builds it alone. Nested inside fw/'s own build (the normal case, via
# fw/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(picorv_boot LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/cmake/picorv-sdk.cmake")

# LIBS picorv-sdk-headers: just picorv_soc.h's include dir; nothing is linked.
picorv_executable(trampoline_elf
    SOURCES trampoline.S
    LIBS picorv-sdk-headers
    LDSCRIPT "${CMAKE_CURRENT_SOURCE_DIR}/trampoline.ld"
    OUTPUT_NAME trampoline)

# --words: the boot ROM is a 32-bit-wide $readmemh array, not spiflash.v's
# byte-addressed model -- no @offset, one word per line, padded to 2048 words.
picorv_image(trampoline "$<TARGET_FILE:trampoline_elf>" trampoline_elf words)
