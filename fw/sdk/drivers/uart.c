/* UART output helpers. No '/' or '%' anywhere: rv32i has no M extension,
 * and staying off __udivsi3 keeps these usable from any context. */

#include "uart.h"

void uart_putc(char c)
{
    if (c == '\n')
        UART->DATA = '\r';
    UART->DATA = (uint32_t)(uint8_t)c;
}

void uart_puts(const char *s)
{
    while (*s)
        uart_putc(*s++);
}

void uart_puthex(uint32_t v)
{
    static const char hex[] = "0123456789abcdef";
    for (int i = 28; i >= 0; i -= 4)
        uart_putc(hex[(v >> i) & 0xf]);
}

/* Repeated subtraction of powers of ten instead of division. */
void uart_putdec(uint32_t v)
{
    static const uint32_t pow10[] = {
        1000000000u, 100000000u, 10000000u, 1000000u, 100000u,
        10000u, 1000u, 100u, 10u,
    };
    int started = 0;

    for (unsigned i = 0; i < sizeof pow10 / sizeof pow10[0]; i++) {
        char d = '0';
        while (v >= pow10[i]) {
            v -= pow10[i];
            d++;
        }
        if (started || d != '0') {
            uart_putc(d);
            started = 1;
        }
    }
    uart_putc((char)('0' + v));
}
