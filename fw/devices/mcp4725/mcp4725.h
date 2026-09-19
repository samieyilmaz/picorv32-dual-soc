/* Driver for the MCP4725 12-bit I2C DAC (e.g. the Adafruit breakout,
 * default address 0x60 with its A0 pin tied low). Header-only, same shape
 * as spi.h/i2c.h -- there is nothing loop-heavy enough here to earn a .c.
 *
 * Uses the MCP4725's "Fast Mode Write" command (datasheet section 6.1):
 * two bytes after the address, no register byte at all -- C2/C1 (byte 1
 * bits 7:6) = 0,0 select fast mode, PD1/PD0 (bits 5:4) pick the
 * power-down mode, D11:D8 fill the rest of byte 1, and D7:D0 are byte 2.
 * This writes only the DAC's volatile output register -- the on-chip
 * EEPROM (the power-on default value) is untouched, so every write here
 * takes effect immediately on VOUT and is lost at power-down. Built on
 * i2c.h; see that header (and rtl/i2c_master.v) for the underlying I2C
 * master's blocking contract.
 */

#ifndef MCP4725_H
#define MCP4725_H

#include <stdint.h>
#include "picorv_soc.h"
#include "i2c.h"

/* Default 7-bit address: fixed 1100, A2=A1=0 (factory), A0 tied low. */
#define MCP4725_ADDR 0x60u

typedef enum {
    MCP4725_PD_NORMAL = 0u, /* output enabled */
    MCP4725_PD_1K     = 1u, /* powered down, VOUT pulled to GND via 1 kOhm */
    MCP4725_PD_100K   = 2u, /* powered down, VOUT pulled to GND via 100 kOhm */
    MCP4725_PD_500K   = 3u, /* powered down, VOUT pulled to GND via 500 kOhm */
} mcp4725_pd_t;

/* Fast-mode-writes `value` (clamped to 12 bits, 0..4095) to the DAC at
 * `addr`. Returns 0 on success (the device ACKed its address), -1 if
 * nothing answered. */
static inline int mcp4725_write(I2C_TypeDef *i2c, uint8_t addr, uint16_t value, mcp4725_pd_t pd)
{
    value &= 0x0FFFu;

    i2c_start(i2c);
    int acked = i2c_write(i2c, (uint8_t)(addr << 1));
    if (acked) {
        i2c_write(i2c, (uint8_t)(((uint8_t)pd << 4) | (uint8_t)(value >> 8)));
        i2c_write(i2c, (uint8_t)(value & 0xFFu));
    }
    i2c_stop(i2c);

    return acked ? 0 : -1;
}

#endif /* MCP4725_H */
