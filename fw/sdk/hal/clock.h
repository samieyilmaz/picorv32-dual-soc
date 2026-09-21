/* Shared "desired frequency -> DIV register value" formulas for
 * peripherals clocked off SYS_CLK_HZ (picorv_soc.h). UART (uart.h) and
 * SPI/I2C (spi.h/i2c.h) each expose a raw DIV register but derive a
 * different clock shape from it, so a caller states the frequency it
 * wants once and gets the DIV value hardware actually needs, instead of
 * hand-deriving it -- and re-deriving it again in a comment at every call
 * site -- for each SYS_CLK_HZ this ever runs at.
 */

#ifndef CLOCK_H
#define CLOCK_H

#include <stdint.h>

/* UART's simpleuart DIV register (uart.h): actual baud = SYS_CLK_HZ / DIV. */
#define CLOCK_UART_DIV(sysclk, baud) \
    ((uint32_t)(((sysclk) + (baud) / 2u) / (baud) - 2u))

/* SPI (spi.h) and I2C (i2c.h) share one clock shape: SCK/SCL runs at
 * SYS_CLK_HZ / (2*(DIV+1)). Rounds sysclk/(2*hz) to the nearest integer
 * before subtracting 1, so the actual clock lands as close to hz as the
 * hardware can reach, on either side of it -- not just at-or-below hz. */
#define CLOCK_HALFPERIOD_DIV(sysclk, hz) \
    ((uint32_t)(((sysclk) + (hz)) / (2u * (hz)) - 1u))

#endif /* CLOCK_H */
