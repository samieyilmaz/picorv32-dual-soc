# The UART ISP bootloader that runs at every reset, baked into the bitstream
# as the boot ROM's initial content (rtl/bootrom.v, BOOTROM_INIT).
#
# Outside fw/examples/ on purpose (see bootloader.ld): its own 8K ROM / 4K
# RAM layout, and links only its own sources plus fw/sdk/'s
# picorv-sdk-drivers library -- never picorv-sdk-startup or picorv-sdk,
# which target the app's layout and IRQ handlers boot doesn't have. Linking
# picorv-sdk-drivers (rather than recompiling hal/uart.c here) also
# brings in picorv-sdk-headers' include dirs transitively.
#
# Standalone: `cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=../sdk/picorv-sdk-toolchain.cmake`
# builds the bootloader alone. Nested inside fw/'s own build (the normal
# case, via fw/CMakeLists.txt's add_subdirectory()), the project() and
# add_subdirectory(sdk) below are skipped/guarded since fw/CMakeLists.txt
# already did both.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  cmake_minimum_required(VERSION 3.20)
  project(picorv_boot LANGUAGES C ASM)
endif()

set(PICORV_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/../sdk" CACHE PATH
    "Location of the picorv SDK (fw/sdk)")
if(NOT TARGET picorv-sdk)
  add_subdirectory("${PICORV_SDK_PATH}" "${CMAKE_BINARY_DIR}/sdk")
endif()
include("${PICORV_SDK_PATH}/picorv-sdk.cmake")

set(BOOT_SRCS
    startup_boot.S
    flash_spi.c
    boot.c)

set(BOOT_LDSCRIPT "${CMAKE_CURRENT_SOURCE_DIR}/bootloader.ld")

# ~1.02 Mbaud (the UART counts DIV+1 clocks per bit, so DIV=48 at 50 MHz is
# 50e6/49; isp.py's nominal 1,000,000 sits ~2% below it, inside UART framing
# tolerance in both directions) and the real sync/frame-idle windows -- one
# bootloader build, used on hardware and in simulation alike (sim/tb_isp.v
# waits out the real BOOT_WAIT_CYCLES/FRAME_IDLE_CYCLES windows).
# FLASH_PHYS_BASE comes from fw/CMakeLists.txt's FLASH_OFFSET instead of
# being restated here -- see boot.c's #ifndef fallback.
picorv_executable(bootloader_elf
    SOURCES ${BOOT_SRCS} LIBS picorv-sdk-drivers LDSCRIPT ${BOOT_LDSCRIPT}
    OUTPUT_NAME bootloader DEFS FLASH_PHYS_BASE=${FLASH_OFFSET}u UART_DIV_VAL=48u)

# --words: the boot ROM is a 32-bit-wide $readmemh array, not spiflash.v's
# byte-addressed model -- no @offset, one word per line, padded to 2048 words.
picorv_image(bootloader "$<TARGET_FILE:bootloader_elf>" bootloader_elf words)

add_custom_target(bootloader DEPENDS bootloader_image)
