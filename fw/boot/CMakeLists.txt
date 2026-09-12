# The UART ISP bootloader that runs at every reset, baked into the bitstream
# as the boot ROM's initial content (rtl/bootrom.v, BOOTROM_INIT).
#
# Outside fw/examples/ on purpose (see bootloader.ld): its own 8K ROM / 4K
# RAM layout, and links only its own sources plus fw/sdk/'s
# picorv-sdk-drivers library -- never picorv-sdk-startup or picorv-sdk,
# which target the app's layout and IRQ handlers boot doesn't have. Linking
# picorv-sdk-drivers (rather than recompiling drivers/uart.c here) also
# brings in picorv-sdk-headers' include dirs transitively.

include("${CMAKE_SOURCE_DIR}/sdk/picorv-sdk.cmake")

set(BOOT_SRCS
    startup_boot.S
    flash_spi.c
    boot.c)

set(BOOT_LDSCRIPT "${CMAKE_CURRENT_SOURCE_DIR}/bootloader.ld")

# Hardware build: 1 Mbaud (50 MHz / (48+2)) and the real sync window.
picorv_executable(bootloader_elf
    SOURCES ${BOOT_SRCS} LIBS picorv-sdk-drivers LDSCRIPT ${BOOT_LDSCRIPT}
    OUTPUT_NAME bootloader DEFS ${BOOT_DEFS} UART_DIV_VAL=48u)

# Sim build: same divider as the hardware but short wait/idle timeouts.
picorv_executable(bootloader_sim_elf
    SOURCES ${BOOT_SRCS} LIBS picorv-sdk-drivers LDSCRIPT ${BOOT_LDSCRIPT}
    OUTPUT_NAME bootloader_sim DEFS ${BOOT_SIM_DEFS})

# --words: the boot ROM is a 32-bit-wide $readmemh array, not spiflash.v's
# byte-addressed model -- no @offset, one word per line, padded to 2048 words.
picorv_image(bootloader "$<TARGET_FILE:bootloader_elf>" bootloader_elf words)
picorv_image(bootloader_sim "$<TARGET_FILE:bootloader_sim_elf>" bootloader_sim_elf words)

add_custom_target(bootloader DEPENDS bootloader_image)
