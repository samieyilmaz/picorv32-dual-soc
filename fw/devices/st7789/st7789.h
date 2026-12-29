/* Driver for an ST7789 240x240 SPI display on Pmod JA (spi.h + gpio.h),
 * ported from an earlier C++ class, ST7789DisplayDevice --
 * a function-per-method port, singleton style like seg7_display.h/uart.h: there is
 * exactly one display, hardwired to JA.spi/JA.gpio (picorv_soc.h's bundle
 * for Pmod JA), so no handle is threaded through every call -- unlike
 * spi.h itself, which still threads an SPI_TypeDef* per call since it also
 * reaches SPI1 (Pmod JB, used for the SD card, see sdspi.h).
 *
 * st7789_init() replaces the reference's constructor (hardware reset pulse,
 * then the full ST7789 init command sequence); everything else keeps the
 * same name and behaviour as its ST7789DisplayDevice counterpart. Call
 * spi_init(JA.spi, ...) (spi.h) before st7789_init() -- this driver only
 * manages CS (via spi.h) and the DC/RST pins (via gpio.h), not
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
 * buffer) -- neither BRAM region on this SoC (main 32 KB, heap 32 KB)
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

/* How the pixel data moves. A chunk of 64 bytes or more that lies in shared
 * memory (the mailbox RAM, __SHARED_BSS: the DMA engine reaches it) goes to the
 * display by a DMA channel, DMA channel 2 unless ST7789_DMA_CH says otherwise,
 * with the core free while it runs; anything else -- a chunk in the core's
 * private RAM, in flash, or not word aligned -- is sent by the CPU as before. A
 * DMA transfer that fails (refused, aborted, timed out) is finished by the CPU.
 * The display's SPI block and a channel's pacing agree on whose FIFO it is: do not
 * mix CPU writes into the same CS window.
 *
 * CPU cycles spent waiting for DMA transfers since reset, on this core. The
 * core sleeps (waitirq) for it, woken by the channel's finish interrupt -- time it
 * is not executing instructions, available to a program that issues a chunk and
 * does its own work before waiting (dma.h, dma_wait_sleep). Zero until a chunk has
 * used DMA. */
uint32_t st7789_dma_wait_cycles(void);

/* Pixel data that does not pass through this driver. After st7789_image_begin(),
 * st7789_stream_begin() selects the panel for data (DC high, CS low) and leaves it
 * that way; whatever then writes JA's TXW register -- the SD driver's DMA channel
 * moving a block straight from the card, see sdspi.h's SDSPI_DISPLAY_SINK -- is
 * pixel data. st7789_stream_end() waits for the words still queued in the TX FIFO
 * to be shifted out and releases CS. Nothing else may use the display's SPI block
 * in between (not st7789_image_write(), not the CPU). */
void st7789_stream_begin(void);
void st7789_stream_end(void);

#endif /* ST7789_H */
