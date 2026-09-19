/* Driver for an ST7789 240x240 SPI display on Pmod JA (spi.h + gpio_out.h),
 * ported from ST7789DisplayDevice.{h,cpp} --
 * a function-per-method port, singleton style like seg7.h/uart.h: there is
 * exactly one display, hardwired to JA.spi/JA.gpio (picorv_soc.h's bundle
 * for Pmod JA), so no handle is threaded through every call -- unlike
 * spi.h itself, which still threads an SPI_TypeDef* per call since it also
 * reaches SPI1 (Pmod JB, used for the SD card, see sdspi.h).
 *
 * st7789_init() replaces the reference's constructor (hardware reset pulse,
 * then the full ST7789 init command sequence); everything else keeps the
 * same name and behaviour as its ST7789DisplayDevice counterpart. Call
 * spi_init(JA.spi, ...) (spi.h) before st7789_init() -- this driver only
 * manages CS (via spi.h) and the DC/RST pins (via gpio_out.h), not
 * CPOL/CPHA/DIV.
 */

#ifndef ST7789_H
#define ST7789_H

#include <stdint.h>

typedef enum {
    ST7789_STYLE_NORMAL,
    ST7789_STYLE_BOLD,
    ST7789_STYLE_DIM,
    ST7789_STYLE_RED,
    ST7789_STYLE_YELLOW,
    ST7789_STYLE_GREEN,
    ST7789_STYLE_CYAN,
} st7789_style_t;

void st7789_init(void);
void st7789_clear(void);
void st7789_print(const char *text);
void st7789_print_styled(const char *text, st7789_style_t style);
void st7789_flush(void);

/* Draws a full-screen 240x240 RGB565 image (115200 bytes, row-major,
 * big-endian per pixel) via the panel's auto-increment RAMWR -- image can
 * point anywhere readable, e.g. an .rodata buffer embedded at build time.
 * Independent of st7789_print()/st7789_flush()'s row-buffer text path --
 * it does not touch the cursor or row buffer, so it is safe to call on
 * its own. Requires the whole 115200-byte frame already in memory; see
 * st7789_image_begin()/st7789_image_write() below for a source (e.g. a
 * file read in chunks) too large to buffer like that. */
void st7789_draw_image(const uint8_t *image);

/* Lower-level pair st7789_draw_image() itself is built on, for streaming
 * a full-screen 240x240 RGB565 frame from a source that can't hand over
 * all 115200 bytes at once (e.g. read off an SD card into a small
 * buffer) -- neither BRAM region on this SoC (main or heap, 64 KB each)
 * is big enough to hold a whole frame, so st7789_draw_image() alone
 * cannot be used for that case.
 *
 * st7789_image_begin() sets the address window to the full screen and
 * issues RAMWR; st7789_image_write() then sends one chunk of pixel data
 * (any length) into that window, called as many times as needed for a
 * total of exactly 115200 bytes across all calls -- RAMWR's own
 * auto-increment addressing (not this driver) tracks position across
 * calls, the same way it already does across st7789_draw_image()'s and
 * st7789_flush()'s internal per-chunk sends. Usage:
 *
 *   st7789_image_begin();
 *   while (more data) st7789_image_write(chunk, chunk_len);
 */
void st7789_image_begin(void);
void st7789_image_write(const uint8_t *chunk, uint32_t len);

#endif /* ST7789_H */
