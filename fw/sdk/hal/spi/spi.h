/**
 * @file spi.h
 * @brief SPI master driver.
 *
 * `JA.spi` (Pmod JA) and `SPI1` (Pmod JB) are two instances of the same block;
 * every function takes the instance to operate on. The driver covers
 * CPOL/CPHA, chip select and data only. A device's other control pins (a
 * display's DC/RST, for example) are plain GPIO: see gpio_out.h.
 *
 * Chip select is entirely software-managed. Keep it asserted across a run of
 * transfers to make a multi-byte transaction:
 * @code
 * spi_cs_select(SPI1);
 * uint8_t status = spi_transfer(SPI1, CMD_READ_STATUS);
 * spi_cs_deselect(SPI1);
 * @endcode
 *
 * @section spi_paths Byte path and burst path
 *
 * The **byte path** (spi_transfer(), spi_write()) moves one byte per call and
 * blocks until the byte is on the wire, so there is no busy flag to poll.
 *
 * The **burst path** is for long runs (a display image, an SD card block).
 * The wire runs unbroken at 16 clocks per byte while the CPU only feeds or
 * drains a small FIFO:
 * - spi_write_word() queues 4 bytes; it only stalls while the TX FIFO is full.
 * - spi_read_start() clocks N bytes in; spi_read_word() / spi_read_byte() pop
 *   them. spi_rx_wait() waits until a given number have arrived.
 *
 * Rules that keep the two paths correct together. The hardware does not
 * enforce them:
 * - **One path per chip-select window.** A byte-path write issued while the
 *   burst path is still streaming is acknowledged but never sent. Before
 *   dropping chip select or going back to the byte path, wait for
 *   `spi_status() & SPI_STAT_BUSY` to clear.
 * - **Pop no more than you asked for.** Reading past the count given to
 *   spi_read_start() blocks forever in spi_read_word().
 * - **Start a receive only between windows**, when the engine is idle. The one
 *   exception is spi_read_abort().
 *
 * The DMA engine (dma.h) feeds and drains the same FIFOs; while a DMA channel
 * uses a block, nothing else may touch that block's FIFOs.
 */

#ifndef SPI_H
#define SPI_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/** SPI mode 0: clock idles low, data sampled on the rising edge. */
#define SPI_MODE0 (0u)
/** SPI mode 1: clock idles low, data sampled on the falling edge. */
#define SPI_MODE1 (SPI_CTRL_CPHA)
/** SPI mode 2: clock idles high, data sampled on the falling edge. */
#define SPI_MODE2 (SPI_CTRL_CPOL)
/** SPI mode 3: clock idles high, data sampled on the rising edge. */
#define SPI_MODE3 (SPI_CTRL_CPOL | SPI_CTRL_CPHA)

/**
 * @brief Set the clock and mode. Chip select starts deasserted.
 * @param spi  Block instance, `JA.spi` or `SPI1`.
 * @param div  Clock divider: SCK = `SYS_CLK_HZ / (2 * (div + 1))`. Derive it
 *             from a wanted frequency with CLOCK_HALFPERIOD_DIV() (clock.h).
 * @param mode One of #SPI_MODE0 .. #SPI_MODE3.
 */
void spi_init(SPI_TypeDef *spi, uint32_t div, uint32_t mode);

/**
 * @brief Assert chip select.
 * @param spi Block instance.
 */
void spi_cs_select(SPI_TypeDef *spi);

/**
 * @brief Deassert chip select.
 * @param spi Block instance.
 */
void spi_cs_deselect(SPI_TypeDef *spi);

/**
 * @brief Send one byte and return the byte received at the same time.
 *
 * Full duplex, MSB first. Blocks for the whole 8-bit transfer.
 *
 * @param spi Block instance.
 * @param tx  Byte to send.
 * @return The byte shifted in.
 */
static inline uint8_t spi_transfer(SPI_TypeDef *spi, uint8_t tx)
{
    /* The read-back pops the burst path's RX FIFO when it has a byte (it never
     * does on this path: the byte path's responses never enter the FIFO) and
     * falls back to the just-shifted-in byte, so this behaves exactly as it
     * always has. */
    spi->DATA = tx;
    return (uint8_t)spi->DATA;
}

/**
 * @brief Send one byte and ignore what comes back.
 *
 * Blocks for the whole 8-bit transfer, like spi_transfer(). Use it when the
 * received byte is not wanted (a display's MISO is not even wired).
 *
 * @param spi Block instance.
 * @param tx  Byte to send.
 */
static inline void spi_write(SPI_TypeDef *spi, uint8_t tx)
{
    /* The same store into DATA as spi_transfer(), so it blocks for the whole
     * 8-bit transfer exactly like it, but the read-back of DATA is left out.
     * The received byte lands in the engine's rx_sr and nowhere else, so
     * dropping the read changes nothing on the wire or in the FIFOs. */
    spi->DATA = tx;
}

/**
 * @brief Burst path: queue 4 bytes for transmission.
 *
 * The first byte on the wire is bits [7:0] (the order a word load from memory
 * would give). Returns at once unless the TX FIFO is full.
 *
 * @param spi Block instance.
 * @param w   Four bytes to send.
 */
static inline void spi_write_word(SPI_TypeDef *spi, uint32_t w)
{
    spi->TXW = w;
}

/**
 * @brief Burst path: clock a number of bytes in.
 *
 * Clears the RX FIFO first, so no stale byte can be read as payload. MOSI is
 * held at 0xFF (the dummy an SD card expects during a data read). Returns at
 * once; the bytes arrive in the background.
 *
 * @param spi Block instance.
 * @param n   Number of bytes to clock in, at most 65535.
 */
void spi_read_start(SPI_TypeDef *spi, uint32_t n);

/**
 * @brief Burst path: stop a receive whose consumer has died.
 *
 * May be called in the middle of a burst. It waits out the byte in flight
 * and leaves the RX FIFO empty and the engine idle, so the next
 * chip-select window starts clean.
 *
 * @param spi Block instance.
 */
void spi_read_abort(SPI_TypeDef *spi);

/**
 * @brief Burst path: pop 4 received bytes, blocking until 4 are queued.
 *
 * The first byte received is in bits [7:0], so the word can be stored to a
 * word-aligned buffer as is.
 *
 * @param spi Block instance.
 * @return The four bytes.
 */
static inline uint32_t spi_read_word(SPI_TypeDef *spi)
{
    return spi->RXW;
}

/**
 * @brief Burst path: pop one received byte.
 *
 * For the tail that no whole word can take, such as the 2-byte CRC after an
 * SD card block. Call spi_rx_wait() first if the byte may still be on the
 * wire.
 *
 * @param spi Block instance.
 * @return The byte.
 */
static inline uint8_t spi_read_byte(SPI_TypeDef *spi)
{
    /* Pops ONE byte off the RX FIFO (the same read the byte path's
     * spi_transfer() does); only meaningful on the burst path, where the
     * bytes this drains are the ones RXN clocked in. */
    return (uint8_t)spi->DATA;
}

/**
 * @brief Burst path: block until a number of received bytes are queued.
 * @param spi Block instance.
 * @param n   Number of bytes to wait for.
 */
void spi_rx_wait(SPI_TypeDef *spi, uint32_t n);

/**
 * @brief Read the status register.
 * @param spi Block instance.
 * @return The STAT register: test #SPI_STAT_BUSY to see whether the engine is
 *         still shifting, and #SPI_STAT_RXCNT_MASK for the RX FIFO fill (see
 *         picorv_soc.h).
 */
static inline uint32_t spi_status(SPI_TypeDef *spi)
{
    /* Snapshot of SPI_STAT_BUSY (see picorv_soc.h for the whole register). */
    return spi->STAT;
}

#endif /* SPI_H */
