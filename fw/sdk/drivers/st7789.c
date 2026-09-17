/* See st7789.h. Ported from
 * ST7789DisplayDevice.cpp -- same command
 * bytes, same init sequence values, same row-buffer/flush/font-draw logic;
 * only the language and the hardware binding underneath changed:
 *
 *   - ISPI::transfer()/IGPIO::write() -> spi_transfer() loops bracketed by
 *     spi_cs_select()/spi_cs_deselect() (this peripheral only shifts one
 *     byte per register write) and spi_dc_command()/spi_dc_data(), all
 *     from spi.h. CS is held for one logical send (one command, one data
 *     run, one chunk) at a time, not per byte.
 *   - The injected IClock -> a local delay_ms(), busy-waiting on the cycle
 *     counter (core_picorv32.h, via picorv_soc.h) -- there is only one
 *     clock source here, nothing to inject.
 *   - m_rowbuf (std::vector) -> a fixed static array in .bss; no heap
 *     needed for this example.
 */

#include <stdint.h>

#include "picorv_soc.h"
#include "spi.h"
#include "st7789.h"
#include "st7789_font8x8.h"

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

/* Busy-wait delay: there is one clock source on this SoC (SYS_CLK_HZ), so
 * unlike the reference's injected IClock, this is just a free function.
 * Unsigned subtraction on the wrapping cycle counter handles wraparound
 * correctly; ms stays well under the ~85 s wrap period at 50 MHz for every
 * call site below (max 500 ms). */
static void delay_ms(uint32_t ms)
{
    uint32_t cycles = ms * (SYS_CLK_HZ / 1000u);
    uint32_t start  = __picorv32_rdcycle();

    while ((__picorv32_rdcycle() - start) < cycles) {
        /* busy wait */
    }
}

static void st7789_send_command(uint8_t cmd)
{
    spi_dc_command();
    spi_cs_select();
    spi_transfer(cmd);
    spi_cs_deselect();
}

static void st7789_send_data_byte(uint8_t data)
{
    spi_dc_data();
    spi_cs_select();
    spi_transfer(data);
    spi_cs_deselect();
}

static void st7789_send_data(const uint8_t *data, uint32_t len)
{
    spi_dc_data();
    spi_cs_select();
    for (uint32_t i = 0; i < len; i++)
        spi_transfer(data[i]);
    spi_cs_deselect();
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
    /* Hardware reset pulse */
    spi_reset_release();
    delay_ms(500);
    spi_reset_assert();
    delay_ms(500);
    spi_reset_release();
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

        if (s_cursor_x + K_CHAR_W > K_WIDTH) {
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
