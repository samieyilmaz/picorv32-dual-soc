/* Driver for the SPI master on Pmod JA (rtl/spi_master.v). Thin inline
 * wrappers only, the same split as seg7.h/uart.h -- there is nothing
 * loop-heavy enough here to earn a spi.c.
 *
 * The hardware does the blocking for you: spi_transfer()'s store into
 * SPI->DATA doesn't return until the 8-bit transfer is done (see
 * picorv_soc.h and rtl/spi_master.v), so there is no busy flag to poll.
 * CS is entirely software-managed -- hold it asserted across a run of
 * spi_transfer() calls for a multi-byte transaction:
 *
 *   spi_cs_select();
 *   uint8_t status = spi_transfer(CMD_READ_STATUS);
 *   spi_cs_deselect();
 */

#ifndef SPI_H
#define SPI_H

#include <stdint.h>
#include "picorv_soc.h"

/* Standard SPI mode numbers, packed straight into SPI->CTRL's CPOL/CPHA
 * bits for spi_init(). */
#define SPI_MODE0 (0u)
#define SPI_MODE1 (SPI_CTRL_CPHA)
#define SPI_MODE2 (SPI_CTRL_CPOL)
#define SPI_MODE3 (SPI_CTRL_CPOL | SPI_CTRL_CPHA)

/* div sets SCK = SYS_CLK_HZ / (2*(div+1)); mode is one of SPI_MODE0..3.
 * CS starts deasserted. */
static inline void spi_init(uint32_t div, uint32_t mode)
{
    SPI->DIV  = div;
    SPI->CTRL = mode & (SPI_CTRL_CPOL | SPI_CTRL_CPHA);
}

static inline void spi_cs_select(void)
{
    SPI->CTRL |= SPI_CTRL_CS;
}

static inline void spi_cs_deselect(void)
{
    SPI->CTRL &= ~SPI_CTRL_CS;
}

/* DC/RST: plain GPIO for an attached display (e.g. ST7789) riding on
 * SPI->CTRL -- see picorv_soc.h. Direct levels, no inversion. */
static inline void spi_dc_command(void)
{
    SPI->CTRL &= ~SPI_CTRL_DC;
}

static inline void spi_dc_data(void)
{
    SPI->CTRL |= SPI_CTRL_DC;
}

/* ST7789 (and most displays with a RST pin): active low -- assert holds
 * the pin low, release lets it go high for normal operation. */
static inline void spi_reset_assert(void)
{
    SPI->CTRL &= ~SPI_CTRL_RST;
}

static inline void spi_reset_release(void)
{
    SPI->CTRL |= SPI_CTRL_RST;
}

/* Full-duplex byte transfer: shifts tx out MSB-first while shifting a byte
 * in, and returns it. Blocks for the whole 8-bit transfer -- see the file
 * header. */
static inline uint8_t spi_transfer(uint8_t tx)
{
    SPI->DATA = tx;
    return (uint8_t)SPI->DATA;
}

#endif /* SPI_H */
