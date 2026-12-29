/* Driver for the SPI master blocks in rtl/spi/spi_master.v -- JA.spi (Pmod JA)
 * and SPI1 (Pmod JB) in picorv_soc.h are the two instances, same struct
 * layout, each function takes the instance to operate on (same p-pointer
 * shape as gpio.c's SWITCH/BUTTON). CPOL/CPHA/CS only -- an attached
 * device's other control pins (e.g. a display's DC/RST) are not SPI
 * protocol and are not here; see gpio.c. Thin wrappers only.
 *
 * The hardware does the blocking for you: spi_transfer()'s store into
 * DATA doesn't return until the 8-bit transfer is done (see picorv_soc.h
 * and rtl/spi/spi_master.v), so there is no busy flag to poll for the byte
 * path. CS is entirely software-managed.
 *
 * ---------------- the burst path ----------------
 *
 * Hot loops (a display image, an SD block read) use a separate register
 * set instead, so the wire runs unbroken at 16 clocks/byte while the CPU
 * only feeds or drains a small FIFO. spi_read_start() writes RXN, which
 * clears the RX FIFO first and holds MOSI 0xFF (an SD card's data dummy);
 * spi_read_word() blocks in the RXW read until 4 bytes are queued, and
 * that blocking is what paces the engine.
 *
 * Rules that keep the two paths correct together (all of it enforced by
 * the drivers, the hardware does not police it):
 *   - one path per CS window: a byte-path DATA write issued while the
 *     burst path is still streaming is not started by the hardware (the
 *     write would be acked at the next byte boundary with its byte never
 *     sent). spi_status()/SPI_STAT_BUSY is the test before dropping CS or
 *     handing the window back to the byte path.
 *   - pops stay within the RXN count: past it the FIFO only ever empties
 *     and an spi_read_word() would block forever.
 *   - RXN is written between windows (engine idle), with ONE sanctioned
 *     exception: spi_read_abort() may be issued mid-burst to kill a
 *     receive whose consumer died -- it waits out the in-flight byte and
 *     leaves the FIFO empty, so the next window starts clean.
 */

#include "hal/spi/spi.h"

void spi_init(SPI_TypeDef *spi, uint32_t div, uint32_t mode)
{
    spi->DIV  = div;
    spi->CTRL = mode & (SPI_CTRL_CPOL | SPI_CTRL_CPHA);
}

void spi_cs_select(SPI_TypeDef *spi)
{
    spi->CTRL |= SPI_CTRL_CS;
}

void spi_cs_deselect(SPI_TypeDef *spi)
{
    spi->CTRL &= ~SPI_CTRL_CS;
}

/* ---------------- burst path (see the file header) ---------------- */

void spi_read_start(SPI_TypeDef *spi, uint32_t n)
{
    spi->RXN = n & 0xFFFFu;
}

/* An error path writes this while the engine is mid-byte (waiting for
 * idle is not an option there: with the consumer dead, busy never falls),
 * and the RTL reroutes the in-flight byte's response away from the FIFO
 * the RXN=0 just cleared -- so after the byte time this wait sees IDLE
 * and the FIFO is empty. The pop covers the one corner the reroute cannot
 * (the clear landing exactly on the push's own cycle, where the FIFO
 * block's if/else already suppresses it -- unreachable, but the check is
 * free). Waiting for IDLE is what makes the NEXT command's first dummy
 * byte real: a DATA write issued while the engine still runs is acked
 * but never started (see "two paths" in the RTL header). */
void spi_read_abort(SPI_TypeDef *spi)
{
    spi->RXN = 0;                            /* count off, FIFO cleared */
    while (spi->STAT & SPI_STAT_BUSY)
        ;                                    /* bounded: the byte in flight, one byte time */
    if (spi->STAT & SPI_STAT_RXCNT_MASK)
        (void)spi->DATA;                     /* discard a byte leaked by the corner above */
}

/* What the CRC tail of an SD block needs: the RXN that clocks those bytes
 * in returns before they have arrived, and a pop made too early would read
 * stale FIFO/rx_sr garbage and then leave the real bytes queued for the
 * next token poll. */
void spi_rx_wait(SPI_TypeDef *spi, uint32_t n)
{
    while (((spi->STAT >> 16) & 0xFFu) < n)
        ;
}
