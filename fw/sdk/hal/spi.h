/* Driver for the SPI master blocks in rtl/spi_master.v -- JA.spi (Pmod JA)
 * and SPI1 (Pmod JB) in picorv_soc.h are the two instances, same struct
 * layout, each function takes the instance to operate on (same p-pointer
 * shape as gpio_in.h's SWITCH/BUTTON). CPOL/CPHA/CS only -- an attached
 * device's other control pins (e.g. a display's DC/RST) are not SPI
 * protocol and are not here; see gpio_out.h. Thin inline wrappers only,
 * the same split as seg7.h/uart.h.
 *
 * The hardware does the blocking for you: spi_transfer()'s store into
 * DATA doesn't return until the 8-bit transfer is done (see picorv_soc.h
 * and rtl/spi_master.v), so there is no busy flag to poll for the byte
 * path. CS is entirely software-managed -- hold it asserted across a run
 * of spi_transfer() calls for a multi-byte transaction:
 *
 *   spi_cs_select(SPI1);
 *   uint8_t status = spi_transfer(SPI1, CMD_READ_STATUS);
 *   spi_cs_deselect(SPI1);
 *
 * ---------------- the burst path ----------------
 *
 * Hot loops (a display image, an SD block read) use a separate register
 * set instead, so the wire runs unbroken at 16 clocks/byte while the CPU
 * only feeds or drains a small FIFO:
 *
 *   spi_write_word()  queue 4 bytes (a lw's memory order: [7:0] first).
 *                     The store stalls only when the TX FIFO is full;
 *                     otherwise it returns and the engine drains behind
 *                     the CPU.
 *   spi_read_start()  clock N more bytes in (MOSI held 0xFF -- an SD
 *                     card's data dummy), clearing the RX FIFO first so
 *                     no stale byte can be read as this stream's payload.
 *                     Returns immediately; spi_read_word() blocks until
 *                     bytes are there, and that blocking paces the engine.
 *   spi_read_word()   pop 4 bytes, first byte in [7:0] (memory order --
 *                     store it to a word-aligned buffer or unpack it).
 *   spi_read_byte()   pop 1 byte off the same FIFO (the DATA read's pop
 *                     side); the sub-word tail no word can take, e.g. the
 *                     2-byte CRC after an SD block.
 *   spi_rx_wait()     block until N bytes are queued -- for the CRC case,
 *                     where the bytes are still being clocked when the
 *                     CPU gets here and a pop would read stale garbage.
 *
 * Rules that keep the two paths correct together (all of it enforced by
 * the drivers here, the hardware does not police it):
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
 * header. The read-back pops the burst path's RX FIFO when it has a byte
 * (it never does on this path: the byte path's responses never enter the
 * FIFO) and falls back to the just-shifted-in byte, so this behaves
 * exactly as it always has. */
static inline uint8_t spi_transfer(SPI_TypeDef *spi, uint8_t tx)
{
    spi->DATA = tx;
    return (uint8_t)spi->DATA;
}

/* Transmit-only byte: the same store into DATA as spi_transfer(), so it
 * blocks for the whole 8-bit transfer exactly like it, but the read-back
 * of DATA is left out. Use it when the received byte is unwanted (a
 * display's MISO is not even wired); the received byte lands in the
 * engine's rx_sr and nowhere else, so dropping the read changes nothing
 * on the wire or in the FIFOs. */
static inline void spi_write(SPI_TypeDef *spi, uint8_t tx)
{
    spi->DATA = tx;
}

/* ---------------- burst path (see the file header) ---------------- */

static inline void spi_write_word(SPI_TypeDef *spi, uint32_t w)
{
    spi->TXW = w;
}

static inline void spi_read_start(SPI_TypeDef *spi, uint32_t n)
{
    spi->RXN = n & 0xFFFFu;
}

/* Kill a stuck burst receive and leave the engine deterministically idle.
 * An error path writes this while the engine is mid-byte (waiting for
 * idle is not an option there: with the consumer dead, busy never falls),
 * and the RTL reroutes the in-flight byte's response away from the FIFO
 * the RXN=0 just cleared -- so after the byte time this wait sees IDLE
 * and the FIFO is empty. The pop covers the one corner the reroute cannot
 * (the clear landing exactly on the push's own cycle, where the FIFO
 * block's if/else already suppresses it -- unreachable, but the check is
 * free). Waiting for IDLE is what makes the NEXT command's first dummy
 * byte real: a DATA write issued while the engine still runs is acked
 * but never started (see "two paths" in the RTL header). */
static inline void spi_read_abort(SPI_TypeDef *spi)
{
    spi->RXN = 0;                            /* count off, FIFO cleared */
    while (spi->STAT & SPI_STAT_BUSY)
        ;                                    /* bounded: the byte in flight, one byte time */
    if (spi->STAT & SPI_STAT_RXCNT_MASK)
        (void)spi->DATA;                     /* discard a byte leaked by the corner above */
}

static inline uint32_t spi_read_word(SPI_TypeDef *spi)
{
    return spi->RXW;
}

/* Pops ONE byte off the RX FIFO (the same read the byte path's
 * spi_transfer() does); only meaningful on the burst path, where the
 * bytes this drains are the ones RXN clocked in. */
static inline uint8_t spi_read_byte(SPI_TypeDef *spi)
{
    return (uint8_t)spi->DATA;
}

/* Blocks until N bytes are queued in the RX FIFO. What the CRC tail of an
 * SD block needs: the RXN that clocks those bytes in returns before they
 * have arrived, and a pop made too early would read stale FIFO/rx_sr
 * garbage and then leave the real bytes queued for the next token poll. */
static inline void spi_rx_wait(SPI_TypeDef *spi, uint32_t n)
{
    while (((spi->STAT >> 16) & 0xFFu) < n)
        ;
}

/* Snapshot of SPI_STAT_BUSY (see picorv_soc.h for the whole register). */
static inline uint32_t spi_status(SPI_TypeDef *spi)
{
    return spi->STAT;
}

#endif /* SPI_H */
