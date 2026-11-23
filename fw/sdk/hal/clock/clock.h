/**
 * @file clock.h
 * @brief Desired-frequency to DIV-register-value formulas.
 *
 * UART, SPI and I2C each expose a raw DIV register but derive a different
 * clock shape from it. State the frequency you want here and get the DIV
 * value the hardware needs for the current SYS_CLK_HZ.
 */

#ifndef CLOCK_H
#define CLOCK_H

#include <stdint.h>

/**
 * @brief DIV value for the UART (see uart.h).
 *
 * The resulting baud rate is `sysclk / (DIV + 2)`; the divider is rounded to
 * the nearest reachable rate.
 *
 * @param sysclk System clock in Hz (normally SYS_CLK_HZ).
 * @param baud   Wanted baud rate.
 */
#define CLOCK_UART_DIV(sysclk, baud) \
    ((uint32_t)(((sysclk) + (baud) / 2u) / (baud) - 2u))

/**
 * @brief DIV value for SPI (spi.h) and I2C (i2c.h).
 *
 * Both run their clock at `sysclk / (2 * (DIV + 1))`. The result is rounded
 * to the nearest reachable frequency, which may land slightly above @p hz.
 *
 * @param sysclk System clock in Hz (normally SYS_CLK_HZ).
 * @param hz     Wanted SCK/SCL frequency.
 */
#define CLOCK_HALFPERIOD_DIV(sysclk, hz) \
    ((uint32_t)(((sysclk) + (hz)) / (2u * (hz)) - 1u))

#endif /* CLOCK_H */
