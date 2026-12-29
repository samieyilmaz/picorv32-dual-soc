/* UART output helpers for the simpleuart in rtl/soc/soc.v. No '/' or '%'
 * anywhere in the printers: they are repeated subtraction against a
 * power-of-ten table, not a divide-hardware limitation any more (this build
 * is rv32im) -- it stays that way so these helpers keep working from any
 * context, including one where hardware div's variable latency or a libgcc
 * call would be unwelcome. */

#include "hal/uart/uart.h"
#include "hal/clock/clock.h"

/* The DIV register value uart_init() programs. A build that needs another
 * rate defines UART_DIV_VAL for this file (the old firmware bootloader did,
 * with -DUART_DIV_VAL=48u: 1 Mbaud at 50 MHz, since the UART runs DIV+2
 * clocks per bit). The default is resolved at
 * compile time, so the divide is constant-folded (no libgcc divide). */
#ifndef UART_DIV_VAL
#define UART_DIV_VAL CLOCK_UART_DIV(SYS_CLK_HZ, UART_BAUD)
#endif

void uart_init(void)
{
    UART->DIV = UART_DIV_VAL;
}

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

/* Non-blocking receive: -1 if no byte is waiting, else the byte 0..255.
 * simpleuart's reg_dat_do reads back all-ones when its 1-byte RX buffer is
 * empty (rtl/vendor/simpleuart.v: "recv_buf_valid ? recv_buf_data : ~0"),
 * which a real received byte can never equal since it is zero-extended
 * from 8 bits -- so the all-ones read is an unambiguous "empty" sentinel.
 * Reading consumes the byte (recv_buf_valid clears on reg_dat_re). */
int uart_getc(void)
{
    uint32_t d = UART->DATA;
    return (d == 0xFFFFFFFFu) ? -1 : (int)d;
}
