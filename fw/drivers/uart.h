/* UART output helpers for the simpleuart in rtl/soc.v. */

#ifndef UART_H
#define UART_H

#include <stdint.h>
#include "picorv_soc.h"

#define UART_BAUD 115200u

/* Overridden by the simulation build: the hardware value is far too slow
 * to simulate. */
#ifndef UART_DIV_VAL
#define UART_DIV_VAL (SYS_CLK_HZ / UART_BAUD)
#endif

/* Inline on purpose: UART_DIV_VAL is resolved in the calling program's
 * translation unit, so the program's SIM_DEFS override applies without a
 * separate sim build of uart.c -- and the divide is constant-folded (no
 * libgcc divide). */
static inline void uart_init(void)
{
    UART->DIV = UART_DIV_VAL;
}

void uart_putc(char c);         /* '\n' goes out as "\r\n" */
void uart_puts(const char *s);
void uart_puthex(uint32_t v);   /* 8 lowercase hex digits, no "0x" */
void uart_putdec(uint32_t v);

#endif /* UART_H */
