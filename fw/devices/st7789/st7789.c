/* See st7789.h. Ported from
 * ST7789DisplayDevice.cpp -- same command
 * bytes, same init sequence values, same row-buffer/flush/font-draw logic;
 * only the language and the hardware binding underneath changed:
 *
 *   - ISPI::transfer() -> spi_transfer() loops bracketed by
 *     spi_cs_select()/spi_cs_deselect() (this peripheral only shifts one
 *     byte per register write), from spi.h, against JA.spi. CS is held for
 *     one logical send (one command, one data run, one chunk) at a time,
 *     not per byte.
 *   - IGPIO::write() -> gpio_pin_set()/gpio_pin_clear() (gpio_out.h)
 *     against K_DC/K_RST below, one gpio_pin_t handle per control pin on
 *     JA.gpio -- plain GPIO, unrelated to the SPI bus itself.
 *   - The injected IClock -> delay.h's delay_ms(), busy-waiting on the
 *     cycle counter (core_picorv32.h, via picorv_soc.h) -- there is only
 *     one clock source here, nothing to inject.
 *   - m_rowbuf (std::vector) -> a fixed static array in .bss; no heap
 *     needed for this example.
 */

#include <stdint.h>

#include "picorv_soc.h"
#include "spi.h"
#include "gpio_out.h"
#include "delay.h"
#include "dma.h"
#include "st7789.h"
#include "st7789_font8x8.h"

/* This display is hardwired to Pmod JA -- see st7789.h's file header for
 * why the driver stays a singleton rather than threading a handle through
 * every call. JA.spi/JA.gpio (picorv_soc.h) are the SPI and DC/RST GPIO
 * blocks bundled as one handle. JA is a compound literal, not a constant
 * expression, so K_DC/K_RST are macros evaluated at each call site rather
 * than file-scope `static const gpio_pin_t` -- see gpio_out.h. */
#define K_DC  ((gpio_pin_t){ JA.gpio, DISP_GPIO_DC  })
#define K_RST ((gpio_pin_t){ JA.gpio, DISP_GPIO_RST })

/* ST7789 command codes */
#define K_CMD_SWRESET   0x01u
#define K_CMD_SLPOUT    0x11u
#define K_CMD_NORON     0x13u
#define K_CMD_INVON     0x21u
#define K_CMD_DISPON    0x29u
#define K_CMD_CASET     0x2Au
#define K_CMD_RASET     0x2Bu
#define K_CMD_RAMWR     0x2Cu
#define K_CMD_MADCTL    0x36u
#define K_CMD_COLMOD    0x3Au
#define K_CMD_PORCTRL   0xB2u
#define K_CMD_GCTRL     0xB7u
#define K_CMD_VCOMS     0xBBu
#define K_CMD_LCMCTRL   0xC0u
#define K_CMD_VDVVRHEN  0xC2u
#define K_CMD_VRH       0xC3u
#define K_CMD_VDV       0xC4u
#define K_CMD_FRCTRL2   0xC6u
#define K_CMD_PWCTRL1   0xD0u
#define K_CMD_PVGAMCTRL 0xE0u
#define K_CMD_NVGAMCTRL 0xE1u

/* Display geometry */
#define K_WIDTH        240u
#define K_HEIGHT       240u
#define K_FONT_W       8u
#define K_FONT_H       8u
#define K_SCALE_X      2u
#define K_SCALE_Y      2u
#define K_CHAR_W       (K_FONT_W * K_SCALE_X)     /* 16 */
#define K_CHAR_H       (K_FONT_H * K_SCALE_Y)     /* 16 */
#define K_ROWBUF_SIZE  (K_WIDTH * K_CHAR_H * 2u)  /* 7680 */
#define K_IMAGE_SIZE   (K_WIDTH * K_HEIGHT * 2u)  /* 115200 */

/* Display constants */
#define K_PIXEL_FORMAT    0x05u
#define K_GATE_CONTROL    0x14u
#define K_VCOM            0x37u
#define K_LCM_CONTROL     0x2Cu
#define K_VDV_VRH_ENABLE  0x01u
#define K_VRH             0x12u
#define K_VDV             0x20u
#define K_FRAME_RATE      0x0Fu
#define K_SPI_CHUNK       4096u
#define K_FONT_CHAR_LIMIT 128u
#define K_DISPLAY_ON      0x7Eu

/* Color definitions (RGB565) */
#define K_COLOR_RED    0xF800u
#define K_COLOR_YELLOW 0xFFE0u
#define K_COLOR_GREEN  0x07E0u
#define K_COLOR_CYAN   0x07FFu
#define K_COLOR_BLUE   0x4208u
#define K_COLOR_WHITE  0xFFFFu

static uint16_t s_cursor_x;
static uint16_t s_cursor_y;
static uint8_t  s_rowbuf[K_ROWBUF_SIZE];

static void st7789_send_command(uint8_t cmd)
{
    gpio_pin_clear(K_DC);
    spi_cs_select(JA.spi);
    spi_transfer(JA.spi, cmd);
    spi_cs_deselect(JA.spi);
}

static void st7789_send_data_byte(uint8_t data)
{
    gpio_pin_set(K_DC);
    spi_cs_select(JA.spi);
    spi_transfer(JA.spi, data);
    spi_cs_deselect(JA.spi);
}

/* The hot loop of every frame (115,200 bytes of an image). It runs on the
 * burst path (rtl/spi_master.v's TXW/RXN/RXW FIFOs), not the byte path:
 * a DATA store blocks the core for the whole 8-bit shift, so the wire
 * gapped for as long as the CPU took to come back with the next byte
 * (~18 clocks/byte after the byte-loop cleanup); with spi_write_word()
 * the CPU queues 4 bytes in one store and runs ahead, the FIFO keeps the
 * engine fed, and the wire runs its floor of 16 clocks/byte with no gap.
 *
 * The loop has to keep up with the wire, which takes 64 clocks per word, and
 * the way the word is made decides that. Built from four byte loads, three
 * shifts and three ORs it costs roughly 80-90 clocks (the core has no barrel
 * shifter, so the shift by 24 alone is ~14), the CPU then falls behind the
 * wire, and the display side of a frame measured 45.3 ms against the wire's
 * 36.9. For a word-aligned buffer -- every image buffer here is -- the word is
 * simply loaded: a RISC-V little-endian lw puts the byte at the lowest address
 * in [7:0], which is the order TXW sends first, so the value is identical to
 * what the byte loop builds, at ~25 clocks. A pointer that is not word-aligned
 * (a stack array, an odd offset) still takes the byte loop, which loads
 * nothing wider than a byte.
 *
 * Ordering rules of the burst path (see spi.h): CS must not drop while
 * bytes are still queued -- a deselect is only safe after SPI_STAT_BUSY
 * clears -- and the byte path must not queue behind a live burst stream,
 * so the short tail (len not a multiple of 4; real image writes are
 * always multiples) waits the engine out before its DATA writes. */
typedef uint32_t __attribute__((may_alias)) st7789_word_t;

/* A run of at least this many bytes in shared memory goes by DMA (below it the
 * channel's set-up and the poll cost more than the CPU loop they replace), and
 * the channel it uses: override at build time if another driver owns channel 2.
 * The limit on the wait only exists so that a stopped core or a dead SPI cannot
 * leave the driver spinning for ever; a full 115,200-byte frame takes ~37 ms. */
#ifndef ST7789_DMA_CH
#define ST7789_DMA_CH 2u
#endif
#define K_DMA_MIN_BYTES   64u
#define K_DMA_TIMEOUT_MS  1000u

static uint32_t s_dma_wait_cycles;   /* see st7789.h */

uint32_t st7789_dma_wait_cycles(void)
{
    return s_dma_wait_cycles;
}

/* The words of data[0, len & ~3) by DMA: TXW is a fixed address, so the channel
 * increments only its source, and the TX FIFO's room paces it. Returns how many
 * BYTES were sent. Normally all of them; on a failure (refused, aborted, timed
 * out) the channel's own count of words still to go says how far it got, and the
 * caller sends the rest by CPU. The CPU is free from dma_start() to the wait that sees
 * the channel stop -- the core sleeps there (waitirq, woken by the channel's finish
 * interrupt), counted in s_dma_wait_cycles. */
static uint32_t st7789_send_dma(const uint8_t *data, uint32_t bytes)
{
    /* The channel is this driver's by convention only: if it is still
     * running someone else's transfer (the same driver on the other core,
     * against a SHARED SPI), the start below would be ignored by the
     * hardware and the wait would return THAT transfer's status -- and
     * (words - CNT) its leftover count, fabricated as our progress.
     * Report "nothing sent by DMA" and let the caller's CPU path do it
     * all. */
    if (dma_busy(ST7789_DMA_CH))
        return 0;

    uint32_t words = bytes >> 2;
    dma_start(ST7789_DMA_CH, dma_addr(data), SPI_TXW_ADDR, words,
              DMA_CTRL_SRC_INC | DMA_CTRL_TREQ(DMA_TREQ_JA_TX) | DMA_CTRL_IRQ_EN);

    /* the core sleeps in waitirq until the channel's finish interrupt (or the
     * timeout); an abort is a finish too, so its interrupt is acknowledged as well */
    uint32_t t0 = __picorv32_rdcycle();
    uint32_t st = dma_wait_sleep(ST7789_DMA_CH, K_DMA_TIMEOUT_MS);
    if (st & DMA_STATUS_BUSY) {
        dma_abort(ST7789_DMA_CH);
        (void)dma_wait(ST7789_DMA_CH);
        dma_intr_clear(1u << ST7789_DMA_CH);
    }
    s_dma_wait_cycles += __picorv32_rdcycle() - t0;

    if (dma_succeeded(dma_status(ST7789_DMA_CH)))
        return bytes;
    return (words - DMA->CH[ST7789_DMA_CH].CNT) << 2;
}

static void st7789_send_data(const uint8_t *data, uint32_t len)
{
    SPI_TypeDef *spi = JA.spi;
    const uint8_t *end4 = data + (len & ~3u);
    const uint8_t *end  = data + len;

    gpio_pin_set(K_DC);
    spi_cs_select(spi);

    /* a big enough run in shared memory: the DMA engine, the CPU left free */
    if (len >= K_DMA_MIN_BYTES && dma_reachable(data, len & ~3u))
        data += st7789_send_dma(data, len & ~3u);

    if (((uintptr_t)data & 3u) == 0u) {
        const st7789_word_t *w    = (const st7789_word_t *)data;
        const st7789_word_t *wend = (const st7789_word_t *)end4;
        while (w != wend)
            spi_write_word(spi, *w++);
        data = end4;
    } else {
        while (data != end4) {
            uint32_t w = (uint32_t)data[0]        |
                         ((uint32_t)data[1] << 8) |
                         ((uint32_t)data[2] << 16)|
                         ((uint32_t)data[3] << 24);
            spi_write_word(spi, w);
            data += 4;
        }
    }
    if (data != end) {
        while (spi_status(spi) & SPI_STAT_BUSY)
            ;
        while (data != end)
            spi_write(spi, *data++);
    }
    while (spi_status(spi) & SPI_STAT_BUSY)
        ;
    spi_cs_deselect(spi);
}

static void st7789_set_address_window(uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1)
{
    st7789_send_command(K_CMD_CASET);
    {
        uint8_t col_data[4] = {
            (uint8_t)(x0 >> 8), (uint8_t)(x0 & 0xFFu),
            (uint8_t)(x1 >> 8), (uint8_t)(x1 & 0xFFu),
        };
        st7789_send_data(col_data, sizeof(col_data));
    }

    st7789_send_command(K_CMD_RASET);
    {
        uint8_t row_data[4] = {
            (uint8_t)(y0 >> 8), (uint8_t)(y0 & 0xFFu),
            (uint8_t)(y1 >> 8), (uint8_t)(y1 & 0xFFu),
        };
        st7789_send_data(row_data, sizeof(row_data));
    }

    st7789_send_command(K_CMD_RAMWR);
}

/* Only lit (foreground) pixels are written; background stays black from
 * the zeroed row buffer. */
static void st7789_draw_char(uint16_t x, char c, uint16_t fg_color)
{
    uint8_t cidx = (uint8_t)c;
    if (cidx >= K_FONT_CHAR_LIMIT)
        return;

    uint8_t fg_hi = (uint8_t)(fg_color >> 8);
    uint8_t fg_lo = (uint8_t)(fg_color & 0xFFu);

    for (uint8_t row = 0; row < K_FONT_H; row++) {
        uint8_t row_bits = k_font8x8[cidx][row];
        for (uint8_t col = 0; col < K_FONT_W; col++) {
            if (((row_bits >> col) & 1u) == 0u)
                continue;

            for (uint8_t sy = 0; sy < K_SCALE_Y; sy++) {
                for (uint8_t sx = 0; sx < K_SCALE_X; sx++) {
                    uint16_t px = (uint16_t)(x + (col * K_SCALE_X) + sx);
                    uint8_t  py = (uint8_t)((row * K_SCALE_Y) + sy);
                    uint32_t i  = (((uint32_t)py * K_WIDTH) + px) * 2u;
                    s_rowbuf[i]     = fg_hi;
                    s_rowbuf[i + 1] = fg_lo;
                }
            }
        }
    }
}

static void st7789_flush_row(void)
{
    st7789_set_address_window(0, s_cursor_y, K_WIDTH - 1, s_cursor_y + K_CHAR_H - 1);

    for (uint32_t offset = 0; offset < K_ROWBUF_SIZE; offset += K_SPI_CHUNK) {
        uint32_t chunk = ((K_ROWBUF_SIZE - offset) < K_SPI_CHUNK)
                         ? (K_ROWBUF_SIZE - offset)
                         : K_SPI_CHUNK;
        st7789_send_data(s_rowbuf + offset, chunk);
    }

    for (uint32_t i = 0; i < K_ROWBUF_SIZE; i++)
        s_rowbuf[i] = 0;
}

static uint16_t st7789_style_to_color(st7789_style_t style)
{
    switch (style) {
    case ST7789_STYLE_RED:    return K_COLOR_RED;
    case ST7789_STYLE_YELLOW: return K_COLOR_YELLOW;
    case ST7789_STYLE_GREEN:  return K_COLOR_GREEN;
    case ST7789_STYLE_CYAN:   return K_COLOR_CYAN;
    case ST7789_STYLE_DIM:    return K_COLOR_BLUE;
    case ST7789_STYLE_BOLD:   /* fall through */
    case ST7789_STYLE_NORMAL: /* fall through */
    default:                 return K_COLOR_WHITE;
    }
}

void st7789_init(void)
{
    /* Hardware reset pulse -- active low: clear holds the pin low, set
     * lets it go high for normal operation. */
    gpio_pin_set(K_RST);
    delay_ms(500);
    gpio_pin_clear(K_RST);
    delay_ms(500);
    gpio_pin_set(K_RST);
    delay_ms(500);

    /* Software reset -- wait 150 ms before sending further commands */
    st7789_send_command(K_CMD_SWRESET);
    delay_ms(150);

    /* Memory access control */
    st7789_send_command(K_CMD_MADCTL);
    st7789_send_data_byte(0x00u);

    /* Porch setting */
    {
        static const uint8_t d[] = {0x0C, 0x0C, 0x00, 0x33, 0x33};
        st7789_send_command(K_CMD_PORCTRL);
        st7789_send_data(d, sizeof(d));
    }

    /* Pixel format: 16-bit RGB565 */
    st7789_send_command(K_CMD_COLMOD);
    st7789_send_data_byte(K_PIXEL_FORMAT);

    /* Gate control */
    st7789_send_command(K_CMD_GCTRL);
    st7789_send_data_byte(K_GATE_CONTROL);

    /* VCOM setting */
    st7789_send_command(K_CMD_VCOMS);
    st7789_send_data_byte(K_VCOM);

    /* LCM control */
    st7789_send_command(K_CMD_LCMCTRL);
    st7789_send_data_byte(K_LCM_CONTROL);

    /* VDV and VRH command enable */
    st7789_send_command(K_CMD_VDVVRHEN);
    st7789_send_data_byte(K_VDV_VRH_ENABLE);

    /* VRH set */
    st7789_send_command(K_CMD_VRH);
    st7789_send_data_byte(K_VRH);

    /* VDV set */
    st7789_send_command(K_CMD_VDV);
    st7789_send_data_byte(K_VDV);

    /* Power control */
    {
        static const uint8_t d[] = {0xA4, 0xA1};
        st7789_send_command(K_CMD_PWCTRL1);
        st7789_send_data(d, sizeof(d));
    }

    /* Frame rate control */
    st7789_send_command(K_CMD_FRCTRL2);
    st7789_send_data_byte(K_FRAME_RATE);

    /* Positive voltage gamma */
    {
        static const uint8_t d[] = {0xD0, 0x04, 0x0D, 0x11, 0x13, 0x2B, 0x3F,
                                     0x54, 0x4C, 0x18, 0x0D, 0x0B, 0x1F, 0x23};
        st7789_send_command(K_CMD_PVGAMCTRL);
        st7789_send_data(d, sizeof(d));
    }

    /* Negative voltage gamma */
    {
        static const uint8_t d[] = {0xD0, 0x04, 0x0C, 0x11, 0x13, 0x2C, 0x3F,
                                     0x44, 0x51, 0x2F, 0x1F, 0x1F, 0x20, 0x23};
        st7789_send_command(K_CMD_NVGAMCTRL);
        st7789_send_data(d, sizeof(d));
    }

    /* Display inversion on (required for IPS panels) */
    st7789_send_command(K_CMD_INVON);

    /* Exit sleep mode -- must come after register configuration */
    st7789_send_command(K_CMD_SLPOUT);
    delay_ms(100);

    /* Normal display mode on */
    st7789_send_command(K_CMD_NORON);

    /* Display on */
    st7789_send_command(K_CMD_DISPON);
    delay_ms(100);
}

/* Resets cursor and zeroes the row buffer. Does NOT send a clear command
 * to the hardware; old display content is overwritten as new rows are
 * flushed during the next render pass. */
void st7789_clear(void)
{
    for (uint32_t i = 0; i < K_ROWBUF_SIZE; i++)
        s_rowbuf[i] = 0;
    s_cursor_x = 0;
    s_cursor_y = 0;
}

/* Sends zero-filled rows from the current cursor position to the bottom of
 * the screen, blanking any content left over from a previous render that
 * had more rows. */
void st7789_flush(void)
{
    for (uint16_t y = s_cursor_y; y + K_CHAR_H <= K_HEIGHT; y += K_CHAR_H) {
        st7789_set_address_window(0, y, K_WIDTH - 1, y + K_CHAR_H - 1);
        for (uint32_t offset = 0; offset < K_ROWBUF_SIZE; offset += K_SPI_CHUNK) {
            uint32_t chunk = ((K_ROWBUF_SIZE - offset) < K_SPI_CHUNK)
                             ? (K_ROWBUF_SIZE - offset)
                             : K_SPI_CHUNK;
            st7789_send_data(s_rowbuf + offset, chunk);
        }
    }
}

/* See st7789.h. Sets the full-screen address window and issues RAMWR;
 * every st7789_image_write() call after this streams straight into it. */
void st7789_image_begin(void)
{
    st7789_set_address_window(0, 0, K_WIDTH - 1, K_HEIGHT - 1);
}

/* See st7789.h. Hold the display selected for pixel data while something else --
 * the SD driver's DMA, straight from the card -- writes it into JA's TXW. */
void st7789_stream_begin(void)
{
    gpio_pin_set(K_DC);
    spi_cs_select(JA.spi);
}

void st7789_stream_end(void)
{
    /* the last words are queued, not yet on the wire: CS may not drop until they are */
    while (spi_status(JA.spi) & SPI_STAT_BUSY)
        ;
    spi_cs_deselect(JA.spi);
}

/* See st7789.h. A thin wrapper over st7789_send_data() -- the "streaming"
 * part is entirely the panel's own RAMWR auto-increment (untouched by CS
 * toggling between calls, the same behavior st7789_draw_image()'s and
 * st7789_flush()'s internal per-chunk sends already rely on), not
 * anything this function tracks itself. */
void st7789_image_write(const uint8_t *chunk, uint32_t len)
{
    st7789_send_data(chunk, len);
}

/* Streams a 240x240 RGB565 buffer (row-major, big-endian per pixel -- the
 * same wire format st7789_flush_row()/st7789_flush() already send) straight
 * to the panel, already fully in memory (image can point anywhere
 * readable -- .rodata or RAM). Just st7789_image_begin()/
 * st7789_image_write() called back-to-back in fixed K_SPI_CHUNK pieces;
 * see st7789_image_write() for a caller that can't hand over all 115200
 * bytes at once. */
void st7789_draw_image(const uint8_t *image)
{
    st7789_image_begin();

    for (uint32_t offset = 0; offset < K_IMAGE_SIZE; offset += K_SPI_CHUNK) {
        uint32_t chunk = ((K_IMAGE_SIZE - offset) < K_SPI_CHUNK)
                         ? (K_IMAGE_SIZE - offset)
                         : K_SPI_CHUNK;
        st7789_image_write(image + offset, chunk);
    }
}

void st7789_print(const char *text)
{
    st7789_print_styled(text, ST7789_STYLE_NORMAL);
}

void st7789_print_styled(const char *text, st7789_style_t style)
{
    uint16_t color = st7789_style_to_color(style);

    for (const char *p = text; *p != '\0'; p++) {
        char c = *p;
        /* Skip non-ASCII bytes (e.g. UTF-8 multi-byte sequences). */
        if ((uint8_t)c > K_DISPLAY_ON)
            continue;

        /* '\n' ends the line: flush the band at the line it belongs to
         * before the buffer is reused for the next one. (It slips past the
         * byte filter above because 0x0A <= K_DISPLAY_ON; without this it
         * would render the font's blank cell for 0x0A instead.) */
        if (c == '\n') {
            st7789_flush_row();
            s_cursor_x = 0;
            s_cursor_y += K_CHAR_H;
            if (s_cursor_y + K_CHAR_H > K_HEIGHT)
                return;
            continue;
        }

        if (s_cursor_x + K_CHAR_W > K_WIDTH) {
            /* Wrap: the glyphs drawn so far belong to the line being
             * wrapped, so flush them at THAT line's band before the
             * buffer starts collecting the next one -- flushing once at
             * the end (as an earlier version did) sent the pre-wrap text
             * to the final band's window, merged with or overwritten by
             * whatever was drawn after the wrap. */
            st7789_flush_row();
            s_cursor_x = 0;
            s_cursor_y += K_CHAR_H;
        }

        if (s_cursor_y + K_CHAR_H > K_HEIGHT)
            return;

        st7789_draw_char(s_cursor_x, c, color);
        s_cursor_x += K_CHAR_W;
    }

    /* Flush the completed row, then advance to next line */
    st7789_flush_row();
    s_cursor_x = 0;
    s_cursor_y += K_CHAR_H;
}
