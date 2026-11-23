/* ST7789: full-speed redraw demo for the display driver on Pmod JA
 * (fw/devices/st7789/st7789.h). No timer, no delay -- main() just redraws the
 * screen back-to-back as fast as it can. A frame counter is the first
 * line, so watching its climb rate shows how fast one clear()/print()/
 * flush() cycle actually runs at the configured SPI clock.
 */

#include "picorv_soc/picorv_soc.h"
#include "hal/clock/clock.h"
#include "hal/spi/spi.h"
#include "st7789.h"

/* Only even divisors of SYS_CLK_HZ are reachable, so 20 MHz itself isn't
 * representable -- CLOCK_HALFPERIOD_DIV rounds to DIV=0 (25 MHz, the
 * closest; DIV=1 would be 12.5 MHz, further away). */
#ifndef SPI_DIV_VAL
#define SPI_DIV_VAL CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 20000000u)
#endif

/* Decimal formatting without '/' or '%' -- repeated subtraction against a
 * power-of-ten table, the same approach as uart.c's uart_putdec(), just
 * into a buffer instead of straight to the UART. buf must be at least 11
 * bytes (10 digits + NUL) for any uint32_t. */
static void fmt_dec(char *buf, uint32_t v)
{
    static const uint32_t pow10[] = {
        1000000000u, 100000000u, 10000000u, 1000000u, 100000u,
        10000u, 1000u, 100u, 10u,
    };
    int started = 0;
    char *p = buf;

    for (unsigned i = 0; i < sizeof pow10 / sizeof pow10[0]; i++) {
        char d = '0';
        while (v >= pow10[i]) {
            v -= pow10[i];
            d++;
        }
        if (started || d != '0') {
            *p++ = d;
            started = 1;
        }
    }
    *p++ = (char)('0' + v);
    *p = '\0';
}

int main(void)
{
    spi_init(JA.spi, SPI_DIV_VAL, SPI_MODE3);
    st7789_init();

    uint32_t frame = 0;

    for (;;) {
        st7789_clear();

        char text[11];
        fmt_dec(text, frame);
        st7789_print_styled(text, ST7789_STYLE_NORMAL);

        st7789_print_styled("Cyan",   ST7789_STYLE_CYAN);
        st7789_print_styled("Green",  ST7789_STYLE_GREEN);
        st7789_print_styled("Yellow", ST7789_STYLE_YELLOW);
        st7789_print_styled("Red",    ST7789_STYLE_RED);
        st7789_print_styled("Dim",    ST7789_STYLE_DIM);

        st7789_flush();
        frame++;
    }
}
