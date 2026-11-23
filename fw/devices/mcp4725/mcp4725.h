/**
 * @file mcp4725.h
 * @brief MCP4725 12-bit I2C DAC (for example the Adafruit breakout).
 *
 * Uses the chip's Fast Mode Write: two bytes after the address, no register
 * byte. It writes only the DAC's output register, so a write takes effect on
 * VOUT immediately and is lost at power-down; the on-chip EEPROM (the
 * power-on default) is never touched.
 *
 * Built on the I2C master (hal/i2c/i2c.h), which blocks for the whole
 * transfer. Call i2c_init() first.
 */

#ifndef MCP4725_H
#define MCP4725_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"
#include "hal/i2c/i2c.h"

/** Default 7-bit address: A2 = A1 = 0 (factory), A0 tied low. */
#define MCP4725_ADDR 0x60u

/** Output state after a write. */
typedef enum {
    MCP4725_PD_NORMAL = 0u, /**< Output enabled. */
    MCP4725_PD_1K     = 1u, /**< Powered down, VOUT pulled to GND through 1 kOhm. */
    MCP4725_PD_100K   = 2u, /**< Powered down, VOUT pulled to GND through 100 kOhm. */
    MCP4725_PD_500K   = 3u, /**< Powered down, VOUT pulled to GND through 500 kOhm. */
} mcp4725_pd_t;

/**
 * @brief Set the DAC output.
 * @param i2c   I2C master, normally `I2C`.
 * @param addr  7-bit device address, normally #MCP4725_ADDR.
 * @param value Output code, 0..4095 (higher bits are masked off).
 * @param pd    Output state after the write.
 * @return 0 on success, -1 if nothing answered at @p addr.
 */
int mcp4725_write(I2C_TypeDef *i2c, uint8_t addr, uint16_t value, mcp4725_pd_t pd);

#endif /* MCP4725_H */
