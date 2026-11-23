/**
 * @file i2c.h
 * @brief I2C master driver (Pmod JB top row: JB7 = SCL, JB8 = SDA).
 *
 * The peripheral is reached as `I2C` (picorv_soc.h). Every call blocks until
 * the START/STOP condition or the 9-clock byte exchange has finished on the
 * wire, so there is no busy flag to poll. Clock stretching by the slave is
 * not supported.
 *
 * Write a value to a device register (8-bit sub-address):
 * @code
 * i2c_start(I2C);
 * if (!i2c_write(I2C, (addr << 1) | 0))   // slave address, write
 *     goto no_device;                     // NACK: nothing answered
 * i2c_write(I2C, reg);                    // register/sub-address byte
 * i2c_write(I2C, value);                  // data byte
 * i2c_stop(I2C);
 * @endcode
 *
 * Read @c n bytes starting at a register, using a repeated start:
 * @code
 * i2c_start(I2C);
 * i2c_write(I2C, (addr << 1) | 0);
 * i2c_write(I2C, reg);
 * i2c_start(I2C);                         // repeated start
 * i2c_write(I2C, (addr << 1) | 1);        // slave address, read
 * for (i = 0; i < n; i++)
 *     buf[i] = i2c_read(I2C, i == n - 1); // NACK only the last byte
 * i2c_stop(I2C);
 * @endcode
 */

#ifndef I2C_H
#define I2C_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/**
 * @brief Set the bus clock and reset the control register.
 *
 * SCL runs at roughly `SYS_CLK_HZ / (2 * (div + 1))` while shifting. Derive
 * @p div from the wanted frequency with CLOCK_HALFPERIOD_DIV() (clock.h). At
 * 50 MHz, 249 gives 100 kHz (standard mode) and 62 gives about 396.8 kHz
 * (fast mode, just under the 400 kHz limit). Choose for the slowest device on
 * the bus and the board's pull-up rise time.
 *
 * @param i2c Peripheral instance, normally `I2C`.
 * @param div Clock divider.
 */
void i2c_init(I2C_TypeDef *i2c, uint32_t div);

/**
 * @brief Issue a START condition.
 *
 * Also works as a repeated START when a transaction is already open. Blocks
 * until the condition is on the bus.
 *
 * @param i2c Peripheral instance, normally `I2C`.
 */
void i2c_start(I2C_TypeDef *i2c);

/**
 * @brief Issue a STOP condition and release the bus.
 *
 * Blocks until the condition is on the bus.
 *
 * @param i2c Peripheral instance, normally `I2C`.
 */
void i2c_stop(I2C_TypeDef *i2c);

/**
 * @brief Send one byte, MSB first, and report whether it was acknowledged.
 *
 * Use it for the address byte (formed as `(addr7 << 1) | rw`) and for data
 * bytes. Blocks for the whole 9-clock exchange.
 *
 * @param i2c  Peripheral instance, normally `I2C`.
 * @param data Byte to send.
 * @return Nonzero if the slave acknowledged, 0 on NACK (no device at that
 *         address, or it rejected the byte).
 */
int i2c_write(I2C_TypeDef *i2c, uint8_t data);

/**
 * @brief Receive one byte, MSB first.
 *
 * Blocks for the whole 9-clock exchange.
 *
 * @param i2c  Peripheral instance, normally `I2C`.
 * @param last Nonzero for the final byte of the read: the master answers with
 *             NACK to tell the slave to stop. Zero answers with ACK (more
 *             bytes wanted).
 * @return The received byte.
 */
uint8_t i2c_read(I2C_TypeDef *i2c, int last);

#endif /* I2C_H */
