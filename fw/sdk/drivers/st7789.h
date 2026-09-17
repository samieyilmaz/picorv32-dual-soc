/* Driver for an ST7789 240x240 SPI display on Pmod JA (spi.h), ported from
 * ST7789DisplayDevice.{h,cpp} -- a
 * function-per-method port, singleton style like seg7.h/uart.h: there is
 * exactly one display and one SPI bus on this board, so no handle is
 * threaded through every call.
 *
 * st7789_init() replaces the reference's constructor (hardware reset pulse,
 * then the full ST7789 init command sequence); everything else keeps the
 * same name and behaviour as its ST7789DisplayDevice counterpart. Call
 * spi_init() (spi.h) before st7789_init() -- this driver only manages the
 * CS/DC/RST bits of SPI->CTRL, not CPOL/CPHA/DIV.
 */

#ifndef ST7789_H
#define ST7789_H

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

#endif /* ST7789_H */
