/* UART output helpers for the simpleuart in rtl/soc.v. */

#ifndef UART_H
#define UART_H

#include <stdint.h>
#include "picorv_soc.h"
#include "clock.h"

#define UART_BAUD 115200u

/* Overridden by fw/boot/CMakeLists.txt (-DUART_DIV_VAL=48u, ~1.02 Mbaud at
 * 50 MHz: the UART runs DIV+1 clocks per bit, so 50e6/49; the PC side's
 * nominal 1,000,000 baud sits ~2% under it, inside framing tolerance): the
 * bootloader's UART ISP protocol needs to match tools/isp.py's rate,
 * not this driver's ordinary console default. */
#ifndef UART_DIV_VAL
#define UART_DIV_VAL CLOCK_UART_DIV(SYS_CLK_HZ, UART_BAUD)
#endif

/* Inline on purpose: UART_DIV_VAL is resolved in the calling program's
 * translation unit, so a program's own -D override (like the bootloader's
 * above) applies without a separate build of uart.c -- and the divide is
 * constant-folded (no libgcc divide). */
static inline void uart_init(void)
{
    UART->DIV = UART_DIV_VAL;
}

void uart_putc(char c);         /* '\n' goes out as "\r\n" */
void uart_puts(const char *s);
void uart_puthex(uint32_t v);   /* 8 lowercase hex digits, no "0x" */
void uart_putdec(uint32_t v);

/* Non-blocking receive: -1 if no byte is waiting, else the byte 0..255.
 * simpleuart's reg_dat_do reads back all-ones when its 1-byte RX buffer is
 * empty (rtl/vendor/simpleuart.v: "recv_buf_valid ? recv_buf_data : ~0"),
 * which a real received byte can never equal since it is zero-extended
 * from 8 bits -- so the all-ones read is an unambiguous "empty" sentinel.
 * Reading consumes the byte (recv_buf_valid clears on reg_dat_re). Inline
 * for the same reason as uart_init(): fw/boot/boot.c polls this in tight
 * loops where call overhead matters. */
static inline int uart_getc(void)
{
    uint32_t d = UART->DATA;
    return (d == 0xFFFFFFFFu) ? -1 : (int)d;
}

#endif /* UART_H */
