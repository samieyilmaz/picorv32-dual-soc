/* Driver for the SPI master blocks in rtl/spi_master.v -- JA.spi (Pmod JA)
 * and SPI1 (Pmod JB) in picorv_soc.h are the two instances, same struct
 * layout, each function takes the instance to operate on (same p-pointer
 * shape as gpio_in.h's SWITCH/BUTTON). CPOL/CPHA/CS only -- an attached
 * device's other control pins (e.g. a display's DC/RST) are not SPI
 * protocol and are not here; see gpio_out.h. Thin inline wrappers only,
 * the same split as seg7.h/uart.h -- there is nothing loop-heavy enough
 * here to earn a spi.c.
 *
 * The hardware does the blocking for you: spi_transfer()'s store into
 * DATA doesn't return until the 8-bit transfer is done (see picorv_soc.h
 * and rtl/spi_master.v), so there is no busy flag to poll. CS is entirely
 * software-managed -- hold it asserted across a run of spi_transfer()
 * calls for a multi-byte transaction:
 *
 *   spi_cs_select(SPI1);
 *   uint8_t status = spi_transfer(SPI1, CMD_READ_STATUS);
 *   spi_cs_deselect(SPI1);
 */

#ifndef SPI_H
#define SPI_H

#include <stdint.h>
#include "picorv_soc.h"

/* Standard SPI mode numbers, packed straight into CTRL's CPOL/CPHA bits
 * for spi_init(). */
#define SPI_MODE0 (0u)
#define SPI_MODE1 (SPI_CTRL_CPHA)
#define SPI_MODE2 (SPI_CTRL_CPOL)
#define SPI_MODE3 (SPI_CTRL_CPOL | SPI_CTRL_CPHA)

/* div sets SCK = SYS_CLK_HZ / (2*(div+1)); mode is one of SPI_MODE0..3.
 * CS starts deasserted. Derive div from a desired SCK with clock.h's
 * CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, hz) rather than hand-computing it. */
static inline void spi_init(SPI_TypeDef *spi, uint32_t div, uint32_t mode)
{
    spi->DIV  = div;
    spi->CTRL = mode & (SPI_CTRL_CPOL | SPI_CTRL_CPHA);
}

static inline void spi_cs_select(SPI_TypeDef *spi)
{
    spi->CTRL |= SPI_CTRL_CS;
}

static inline void spi_cs_deselect(SPI_TypeDef *spi)
{
    spi->CTRL &= ~SPI_CTRL_CS;
}

/* Full-duplex byte transfer: shifts tx out MSB-first while shifting a byte
 * in, and returns it. Blocks for the whole 8-bit transfer -- see the file
 * header. */
static inline uint8_t spi_transfer(SPI_TypeDef *spi, uint8_t tx)
{
    spi->DATA = tx;
    return (uint8_t)spi->DATA;
}

#endif /* SPI_H */
