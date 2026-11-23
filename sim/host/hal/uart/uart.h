/* Host-test stand-in for fw/sdk/hal/uart/uart.h: sdspi.c does not print, but
 * this keeps the shadow set complete if it ever includes it. */
#ifndef UART_H
#define UART_H
#include <stdint.h>
static inline void uart_putc(char c) { (void)c; }
static inline void uart_puts(const char *s) { (void)s; }
#endif
