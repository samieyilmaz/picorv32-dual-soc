/**
 * @file uart.h
 * @brief UART console output and non-blocking input.
 *
 * Call uart_init() once before the first use. Output calls block until the
 * byte has been handed to the transmitter. On a dual-core program the UART
 * belongs to core 0 unless ipc_setup() hands it to core 1.
 */

#ifndef UART_H
#define UART_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/** Baud rate uart_init() programs. */
#define UART_BAUD 115200u

/**
 * @brief Set the baud rate to #UART_BAUD.
 *
 * The divider is chosen when the SDK is built; define `UART_DIV_VAL` for
 * the SDK's uart.c to use another one.
 */
void uart_init(void);

/**
 * @brief Send one character.
 * @param c Character to send. `'\n'` goes out as `"\r\n"`.
 */
void uart_putc(char c);

/**
 * @brief Send a NUL-terminated string.
 * @param s String to send; `'\n'` goes out as `"\r\n"`.
 */
void uart_puts(const char *s);

/**
 * @brief Send a value as 8 lowercase hex digits, without a `0x` prefix.
 * @param v Value to send.
 */
void uart_puthex(uint32_t v);

/**
 * @brief Send a value in decimal, without leading zeros.
 * @param v Value to send.
 */
void uart_putdec(uint32_t v);

/**
 * @brief Receive one byte without waiting.
 * @return The byte (0..255), or -1 if none is waiting. Reading consumes it.
 */
int uart_getc(void);

#endif /* UART_H */
