/* Bitbang SPI-mode-0 driver for the onboard QSPI flash, driven entirely
 * through SPIMEM->CFG (see the SPIMEM_CFG_* masks in picorv_soc.h) with
 * config_en = 0. This is the ONLY way fw/boot/boot.c touches the flash:
 * it never reads the memory-mapped flash window (FLASH_BASE, 2 MB),
 * so spimemio's own state machine and flash_cache in front of it stay
 * completely uninvolved -- see docs/flash-cache.md (the cache's read-only
 * rationale) and docs/in-system-programming.md (the invariant restated
 * for the bootloader: flash_cache is still cold when the app starts).
 *
 * Addresses here are physical 24-bit flash byte offsets (0x000000 up to
 * the chip's top), NOT CPU addresses and NOT app-region-relative offsets:
 * boot.c's command handlers add the +2 MB bias (FLASH_PHYS_BASE) before
 * calling in here, the same bias rtl/soc.v applies to the memory-mapped
 * window.
 */

#ifndef FLASH_SPI_H
#define FLASH_SPI_H

#include <stdint.h>

/* 0xFF (exit continuous-read) then 0xAB (release from power-down). Call
 * once at boot before any other flash_* function. */
void flash_init(void);

/* 0x9F: manufacturer + 2 device-ID bytes, packed as byte0 | byte1<<8 |
 * byte2<<16 (byte 3 == 0) -- the exact layout the 'I' reply puts on the
 * wire. */
uint32_t flash_jedec(void);

/* 0x05: raw status register. */
uint8_t flash_status(void);

/* 1 if any block-protect bit (SR[5:2]) is set. flash_erase_4k() and
 * flash_program_page() both refuse (return -1) when this is true, so a
 * caller need not check it separately -- exposed so boot.c's 'E'/'W'
 * handlers can NAK before even touching the wire-protocol payload. */
int flash_bp_set(void);

/* 0x03 + 3-byte address, len bytes clocked out with dummy 0x00 writes.
 * For the small, one-shot reads (the app-image canary at boot, mainly);
 * built on the streaming primitives below. */
void flash_read(uint32_t addr, uint8_t *buf, uint32_t len);

/* Streaming read: selects the chip, issues 0x03 + address, and leaves the
 * bus held so flash_read_byte() can clock out the next sequential byte at
 * a time -- used by boot.c's 'C' handler to CRC up to the whole 2 MB app
 * region without ever buffering it (the bootloader has 4 KB of RAM
 * total). flash_read() above is just this loop with a byte buffer. */
void    flash_read_begin(uint32_t addr);
uint8_t flash_read_byte(void);
void    flash_read_end(void);

/* 0x06 (write-enable) then 0x20 + 3-byte address, then poll 0x05 until
 * WIP (SR[0]) clears. Returns 0 on success, -1 if a block-protect bit is
 * set (refused before anything is sent). */
int flash_erase_4k(uint32_t addr);

/* 0x06 then 0xC7 (chip erase, no address), then poll WIP. Wipes the WHOLE
 * 4 MB device -- bitstream region included, not just the app region -- so
 * it exists for recovery/blank-slate flows, and takes tens of seconds on
 * a real part (the caller sits silent on the UART the whole time; the
 * host must allow for it). Returns 0 on success, -1 if a block-protect
 * bit is set (refused before anything is sent). */
int flash_erase_chip(void);

/* 0x06 then 0x02 + 3-byte address + up to 256 data bytes, then poll WIP.
 * len must be 1..256 and [addr, addr+len) must not cross a 256 B page
 * boundary -- the caller (boot.c's 'W' handler) splits a write that
 * spans pages into multiple calls. Returns 0 on success, -1 if len is
 * out of range or a block-protect bit is set. */
int flash_program_page(uint32_t addr, const uint8_t *buf, uint32_t len);

/* Deselects the chip (CSB high) and then sets config_en = 1, handing the
 * bus back to spimemio, which replays its own 0xFF/0xAB/0x03 init
 * sequence on the next memory-mapped access. Called right before jumping
 * to the app. */
void flash_release(void);

#endif /* FLASH_SPI_H */
