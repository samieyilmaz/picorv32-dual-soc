/* Driver for the I2C master block in rtl/i2c_master.v -- Pmod JB's top row
 * (JB7 SCL, JB8 SDA), reached as I2C (picorv_soc.h). Thin inline wrappers
 * only, the same split as spi.h/gpio_out.h -- there is nothing loop-heavy
 * enough here to earn an i2c.c.
 *
 * The hardware does the blocking for you, the same contract spi.h
 * documents for SPI: i2c_start()/i2c_stop()/i2c_write()/i2c_read() don't
 * return until the requested START/STOP condition or 9-clock byte
 * exchange is actually done (see picorv_soc.h and rtl/i2c_master.v), so
 * there is no busy flag to poll.
 *
 * A write transaction to a device with an 8-bit sub-address:
 *
 *   i2c_start(I2C);
 *   if (!i2c_write(I2C, (addr << 1) | 0))   // slave address, write
 *       goto no_device;                     // NACK: nothing answered
 *   i2c_write(I2C, reg);                    // register/sub-address byte
 *   i2c_write(I2C, value);                  // data byte
 *   i2c_stop(I2C);
 *
 * and a repeated-start read of `n` bytes starting at that sub-address:
 *
 *   i2c_start(I2C);
 *   i2c_write(I2C, (addr << 1) | 0);
 *   i2c_write(I2C, reg);
 *   i2c_start(I2C);                         // repeated start
 *   i2c_write(I2C, (addr << 1) | 1);        // slave address, read
 *   for (i = 0; i < n; i++)
 *       buf[i] = i2c_read(I2C, i == n - 1); // NACK only the last byte
 *   i2c_stop(I2C);
 */

#ifndef I2C_H
#define I2C_H

#include <stdint.h>
#include "picorv_soc.h"

/* div sets each internal phase a bit (or a START/STOP edge) takes to
 * DIV+1 clk cycles -- a bit period is 2 phases (1 low, 1 high), so SCL
 * runs at roughly SYS_CLK_HZ / (2*(DIV+1)) while shifting, the same
 * halfperiod shape as spi.h's DIV -- derive it from a desired SCL with
 * clock.h's CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, hz) rather than hand-
 * computing it. E.g. at SYS_CLK_HZ = 50 MHz, DIV = 249 gives exactly
 * 100 kHz (standard mode); DIV = 62 gives ~396.8 kHz (fast mode, just
 * under the 400 kHz cap) -- pick generously for the slowest device on the
 * bus and the board's actual pull-up rise time, since there is no
 * clock-stretching support (see rtl/i2c_master.v). CTRL starts cleared
 * (NACK deasserted). */
static inline void i2c_init(I2C_TypeDef *i2c, uint32_t div)
{
    i2c->DIV  = div;
    i2c->CTRL = 0;
}

/* Issues a START condition, or a repeated START if a transaction is
 * already open (no STOP since the last START) -- the sequence on the wire
 * is identical either way. Blocks until it is on the bus. A plain write,
 * not read-modify-write, so this also clears CTRL.NACK -- harmless, since
 * i2c_read() below always sets it fresh right before it matters. */
static inline void i2c_start(I2C_TypeDef *i2c)
{
    i2c->CTRL = I2C_CTRL_START;
}

/* Issues a STOP condition, releasing the bus. Blocks until it is on the
 * bus. Also clears CTRL.NACK -- see i2c_start() above. */
static inline void i2c_stop(I2C_TypeDef *i2c)
{
    i2c->CTRL = I2C_CTRL_STOP;
}

/* Transmits one byte (an address byte formed by the caller as
 * (addr7 << 1) | rw, or a data byte), MSB-first, and returns whether the
 * slave acknowledged it: nonzero (true) = ACK, 0 (false) = NACK -- no
 * device at that address, or it rejected the byte. Blocks for the whole
 * 9-clock exchange. */
static inline int i2c_write(I2C_TypeDef *i2c, uint8_t data)
{
    i2c->DATA = data;
    return (i2c->CTRL & I2C_CTRL_RXACK) == 0;
}

/* Receives one byte MSB-first from the slave, driving an ACK on the 9th
 * clock (more bytes wanted) or a NACK if `last` is nonzero (this is the
 * final byte of the read -- tells the slave to stop). Blocks for the
 * whole 9-clock exchange. */
static inline uint8_t i2c_read(I2C_TypeDef *i2c, int last)
{
    if (last)
        i2c->CTRL |= I2C_CTRL_NACK;
    else
        i2c->CTRL &= ~I2C_CTRL_NACK;

    return (uint8_t)i2c->DATA;
}

#endif /* I2C_H */
