/* Host-test stand-in for fw/sdk/hal/dma/dma.h: the same function names, so that
 * fw/devices/sdspi/sdspi.c builds unchanged and its DMA path runs against the
 * software SD card. The "mailbox RAM" is an array (host_mbox, defined in
 * sim/sdcard/sdspi_host_test.c): a pointer is DMA-reachable when it points into it,
 * and dma_addr() turns it into a MBOX_BASE-relative bus address, because a host
 * pointer does not fit the 32-bit address the real engine takes.
 *
 * The engine itself is modelled for the one transfer the SD driver makes --
 * SPI1's RXW into memory -- and runs to completion inside dma_start(): each
 * word comes from spi_read_word() (the mock spi.h), so the byte stream the
 * card sees is exactly what the real engine would clock. The hardware's pacing
 * (the RX FIFO's DREQ) has no meaning here; what is checked is the driver's
 * sequencing -- RXN first, the right word count, the CRC bytes after -- and
 * that the data lands in the right place. A test can make the next transfer
 * fail (host_dma_fail_next) to exercise the driver's error path. */
#ifndef DMA_H
#define DMA_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"
#include "hal/spi/spi.h"

extern uint8_t host_mbox[MBOX_SIZE];
extern int     host_dma_fail_next;       /* 1: the next transfer ends with ERR after one word */
extern int     host_dma_starts;          /* transfers started, for the tests */

#define DMA_CTRL_START    (1u << 0)
#define DMA_CTRL_SRC_INC  (1u << 1)
#define DMA_CTRL_DST_INC  (1u << 2)
#define DMA_CTRL_TREQ(n)  ((uint32_t)(n) << 3)
#define DMA_CTRL_IRQ_EN   (1u << 6)
#define DMA_TREQ_SPI1_RX  4u
#define DMA_STATUS_BUSY   (1u << 0)
#define DMA_STATUS_DONE   (1u << 1)
#define DMA_STATUS_ERR    (1u << 2)

static inline int dma_reachable(const void *p, uint32_t bytes)
{
    const uint8_t *b = (const uint8_t *)p;
    return ((bytes & 3u) == 0u) && (((uintptr_t)p & 3u) == 0u) &&
           b >= host_mbox && bytes <= MBOX_SIZE &&
           (uint32_t)(b - host_mbox) <= MBOX_SIZE - bytes;
}

static inline uint32_t dma_addr(const void *p)
{
    return MBOX_BASE + (uint32_t)((const uint8_t *)p - host_mbox);
}

extern uint32_t host_dma_status;

/* what the display's TXW would have been given (RXW -> TXW transfers) */
extern uint8_t  host_lcd[1 << 16];
extern uint32_t host_lcd_n;

static inline void dma_start(unsigned ch, uint32_t src, uint32_t dst, uint32_t words, uint32_t ctrl)
{
    (void)ch; (void)ctrl;
    host_dma_starts++;
    host_dma_status = 0;
    uint32_t n = host_dma_fail_next ? 1u : words;
    for (uint32_t i = 0; i < n; i++) {
        if (src == SPI1_RXW_ADDR && dst == SPI_TXW_ADDR) {
            uint32_t w = spi_read_word(SPI1);
            for (int b = 0; b < 4; b++)
                if (host_lcd_n < sizeof host_lcd)
                    host_lcd[host_lcd_n++] = (uint8_t)(w >> (8 * b));
        } else if (src == SPI1_RXW_ADDR) {
            uint32_t w = spi_read_word(SPI1);
            uint8_t *d = host_mbox + (dst - MBOX_BASE) + 4u * i;
            d[0] = (uint8_t)w; d[1] = (uint8_t)(w >> 8); d[2] = (uint8_t)(w >> 16); d[3] = (uint8_t)(w >> 24);
        }
    }
    host_dma_status = host_dma_fail_next ? DMA_STATUS_ERR : DMA_STATUS_DONE;
    host_dma_fail_next = 0;
}

static inline uint32_t dma_status(unsigned ch) { (void)ch; return host_dma_status; }
static inline uint32_t dma_wait(unsigned ch)   { (void)ch; return host_dma_status; }
/* the mock's transfers run to completion inside dma_start(), so a channel
 * is never busy when it is inspected: the sdspi driver's cross-core
 * collision guard (dma_busy() before dma_start()) always passes here,
 * which is the single-core behaviour the host test means to exercise */
static inline int dma_busy(unsigned ch) { (void)ch; return 0; }
/* the mock's transfers run to completion inside dma_start(), so there is nothing to sleep for */
static inline uint32_t dma_wait_sleep(unsigned ch, uint32_t timeout_ms) { (void)ch; (void)timeout_ms; return host_dma_status; }
static inline uint32_t dma_wait_sleep_or_abort(unsigned ch, uint32_t timeout_ms) { (void)ch; (void)timeout_ms; return host_dma_status; }
static inline void dma_intr_clear(uint32_t mask) { (void)mask; }
static inline int dma_succeeded(uint32_t s)    { return (s & (DMA_STATUS_DONE | DMA_STATUS_ERR)) == DMA_STATUS_DONE; }
static inline void dma_abort(unsigned ch)      { (void)ch; }

#endif /* DMA_H */
