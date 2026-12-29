/* Driver for the MCP4725 12-bit I2C DAC (e.g. the Adafruit breakout, default
 * address 0x60 with its A0 pin tied low).
 *
 * Uses the MCP4725's "Fast Mode Write" command (datasheet section 6.1):
 * two bytes after the address, no register byte at all -- C2/C1 (byte 1
 * bits 7:6) = 0,0 select fast mode, PD1/PD0 (bits 5:4) pick the
 * power-down mode, D11:D8 fill the rest of byte 1, and D7:D0 are byte 2.
 * This writes only the DAC's volatile output register -- the on-chip
 * EEPROM (the power-on default value) is untouched, so every write here
 * takes effect immediately on VOUT and is lost at power-down. Built on
 * hal/i2c; see that driver (and rtl/i2c/i2c_master.v) for the underlying I2C
 * master's blocking contract.
 */

#include "mcp4725.h"

/* One open transaction, START to STOP: the address byte, then both data
 * bytes (rtl/i2c/i2c_master.v allows several bytes between one START and STOP).
 * The data bytes are only sent if the address was ACKed. */
int mcp4725_write(I2C_TypeDef *i2c, uint8_t addr, uint16_t value, mcp4725_pd_t pd)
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
