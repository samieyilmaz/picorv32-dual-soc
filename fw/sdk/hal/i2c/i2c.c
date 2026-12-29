/* Driver for the I2C master block in rtl/i2c/i2c_master.v -- Pmod JB's top row
 * (JB7 SCL, JB8 SDA), reached as I2C (picorv_soc.h). Thin wrappers over the
 * registers, the same shape as spi.c/gpio.c.
 *
 * The hardware does the blocking for you, the same contract spi.h
 * documents for SPI: i2c_start()/i2c_stop()/i2c_write()/i2c_read() don't
 * return until the requested START/STOP condition or 9-clock byte
 * exchange is actually done (see picorv_soc.h and rtl/i2c/i2c_master.v), so
 * there is no busy flag to poll.
 */

#include "hal/i2c/i2c.h"

/* div sets each internal phase a bit (or a START/STOP edge) takes to
 * DIV+1 clk cycles -- a bit period is 2 phases (1 low, 1 high), so SCL
 * runs at roughly SYS_CLK_HZ / (2*(DIV+1)) while shifting, the same
 * halfperiod shape as spi's DIV. There is no clock-stretching support (see
 * rtl/i2c/i2c_master.v), so the divider has to be picked generously for the
 * slowest device on the bus and the board's actual pull-up rise time.
 * CTRL starts cleared (NACK deasserted). */
void i2c_init(I2C_TypeDef *i2c, uint32_t div)
{
    i2c->DIV  = div;
    i2c->CTRL = 0;
}

/* A repeated START is the same sequence on the wire as a START, so one
 * register write covers both. A plain write, not read-modify-write, so this
 * also clears CTRL.NACK -- harmless, since i2c_read() below always sets it
 * fresh right before it matters. */
void i2c_start(I2C_TypeDef *i2c)
{
    i2c->CTRL = I2C_CTRL_START;
}

/* Also clears CTRL.NACK -- see i2c_start() above. */
void i2c_stop(I2C_TypeDef *i2c)
{
    i2c->CTRL = I2C_CTRL_STOP;
}

/* The store to DATA starts the 9-clock exchange and does not return until
 * it is over; the slave's ACK bit is then in CTRL.RXACK (0 = ACK). */
int i2c_write(I2C_TypeDef *i2c, uint8_t data)
{
    i2c->DATA = data;
    return (i2c->CTRL & I2C_CTRL_RXACK) == 0;
}

/* NACK has to be set before the DATA read, because that read is what
 * starts the exchange and the master's answer goes out on its 9th clock. */
uint8_t i2c_read(I2C_TypeDef *i2c, int last)
{
    if (last)
        i2c->CTRL |= I2C_CTRL_NACK;
    else
        i2c->CTRL &= ~I2C_CTRL_NACK;

    return (uint8_t)i2c->DATA;
}
