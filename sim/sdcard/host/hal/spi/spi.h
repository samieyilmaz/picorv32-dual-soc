/* Host-test stand-in for fw/sdk/hal/spi/spi.h: the same function names, but a
 * byte transfer goes to the software SD card (sdcard_xfer) and chip select
 * to sdcard_cs, both defined in sim/sdcard/sdspi_host_test.c. Nothing here is
 * time-based: a byte is only ever "clocked" inside spi_transfer(), which is
 * how the mock card knows the clock is stopped between driver calls. */
#ifndef SPI_H
#define SPI_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

#define SPI_MODE0 (0u)

uint8_t sdcard_xfer(uint8_t tx);
void    sdcard_cs(int asserted);
void    sdcard_set_div(uint32_t div);

static inline void spi_init(SPI_TypeDef *spi, uint32_t div, uint32_t mode)
{
    spi->DIV  = div;
    spi->CTRL = mode;
    sdcard_set_div(div);
    sdcard_cs(0);
}

static inline void spi_cs_select(SPI_TypeDef *spi)
{
    spi->CTRL |= SPI_CTRL_CS;
    sdcard_cs(1);
}

static inline void spi_cs_deselect(SPI_TypeDef *spi)
{
    spi->CTRL &= ~SPI_CTRL_CS;
    sdcard_cs(0);
}

static inline uint8_t spi_transfer(SPI_TypeDef *spi, uint8_t tx)
{
    (void)spi;
    host_cycles += 1000u;
    return sdcard_xfer(tx);
}

/* Burst-path stand-ins, same names and contracts as fw/sdk/hal/spi/spi.h but
 * against the software card: a byte is only "clocked" inside sdcard_xfer,
 * so spi_read_start() here clocks its whole count up front into a queue
 * and spi_read_word()/spi_read_byte() just pop it. On the wire the byte
 * sequence and clock count are identical to the hardware's (the real
 * engine spreads the same N dummy clocks over the same transfer); only
 * the stall placement differs, and the mock card sees neither stalls nor
 * FIFOs. The queue's depth is sized for the largest single read_start
 * the driver issues (one 512-byte block). */
static uint8_t host_rxq[512];
static uint32_t host_rxq_n;
static uint32_t host_rxq_head;

static inline void spi_write_word(SPI_TypeDef *spi, uint32_t w)
{
    (void)spi;
    host_cycles += 20u;
    for (int i = 0; i < 4; i++)
        (void)sdcard_xfer((uint8_t)(w >> (8 * i)));
}

static inline void spi_read_start(SPI_TypeDef *spi, uint32_t n)
{
    (void)spi;
    host_rxq_n = 0;
    host_rxq_head = 0;
    for (uint32_t i = 0; i < n; i++) {
        host_rxq[host_rxq_n++] = sdcard_xfer(0xFFu);
        host_cycles += 1000u;
    }
}

/* The mock of the real header's spi_read_abort(): the RXN=0 that clears the
 * receive FIFO. Here the "FIFO" is host_rxq, clocked up front by
 * spi_read_start(), so dropping it is the whole job -- spi_status() always
 * reads idle, the real one's wait-for-idle and defensive pop have nothing
 * to do. */
static inline void spi_read_abort(SPI_TypeDef *spi)
{
    (void)spi;
    host_rxq_n = 0;
    host_rxq_head = 0;
}

static inline uint32_t spi_read_word(SPI_TypeDef *spi)
{
    uint32_t w = 0;
    for (int i = 0; i < 4; i++) {
        w |= (uint32_t)host_rxq[host_rxq_head++] << (8 * i);
        host_cycles += 250u;
    }
    (void)spi;
    return w;
}

static inline uint8_t spi_read_byte(SPI_TypeDef *spi)
{
    (void)spi;
    host_cycles += 250u;
    return host_rxq[host_rxq_head++];
}

static inline void spi_rx_wait(SPI_TypeDef *spi, uint32_t n)
{
    (void)spi;
    (void)n;    /* the queue was filled by spi_read_start() already */
}

static inline uint32_t spi_status(SPI_TypeDef *spi)
{
    (void)spi;
    return 0u;
}

#endif
