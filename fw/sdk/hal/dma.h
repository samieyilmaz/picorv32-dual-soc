/* Driver for the DMA engine (rtl/dma.v, docs/dma-design.md): four channels that
 * move 32-bit words between memory and the SPI blocks' FIFOs while the core does
 * something else. Thin inline wrappers over DMA_TypeDef (picorv_soc.h), the same
 * split as spi.h; nothing here is loop-heavy enough to earn a dma.c.
 *
 * What a channel can reach. Only the mailbox RAM (MBOX_BASE..+MBOX_SIZE, the
 * firmware's .shared/.shared_bss) and the two SPI blocks' registers. A core's
 * private RAM, its heap and the flash are not on the engine's bus at all, so a
 * buffer a channel is to read or fill must live in shared memory --
 * dma_reachable() is the test a driver makes before choosing the DMA path over
 * its CPU loop. Words only: addresses are word aligned and a transfer is a whole
 * number of words.
 *
 * Whose authority. A channel acts for the core that started it, with that
 * core's peripheral ownership (ipc.h): a channel started by a core that may not
 * use SPI1 cannot reach SPI1 either; the access is refused, the channel stops
 * with DMA_STATUS_ERR and nothing reaches the peripheral. It never raises a bus
 * fault. Its finish interrupt, DMA_CTRL_IRQ_EN, is IRQ8_IRQn of the starting core.
 *
 * Sending a buffer to the display, the shape every use has:
 *
 *   gpio_pin_set(K_DC); spi_cs_select(JA.spi);
 *   dma_start(1, (uint32_t)buf, SPI_TXW_ADDR, words,
 *             DMA_CTRL_SRC_INC | DMA_CTRL_TREQ(DMA_TREQ_JA_TX));
 *   dma_wait(1);                    // the last word is only QUEUED when this returns
 *   while (spi_status(JA.spi) & SPI_STAT_BUSY) ;   // ... and now it has been shifted out
 *   spi_cs_deselect(JA.spi);
 *
 * (TXW/RXW are fixed addresses, so the channel sets SRC_INC or DST_INC only for
 * the memory side.) While a channel uses a FIFO nothing else -- the CPU, another
 * channel -- may: a data request that was up when a word started is what keeps
 * the engine from ever stalling the bus on the peripheral.
 *
 * Chaining (DMA_CTRL_CHAIN_TO). A channel that finishes can start another, but
 * the engine copies no configuration: it fires the target's START register as
 * it stands at the finishing word. A chained-to channel must therefore be FULLY
 * programmed (SRC, DST, CNT and CTRL) BEFORE the chaining channel can finish --
 * a chain that lands while you are mid-way through reprogramming the target
 * starts it with the new count and the stale CTRL (wrong pacing, wrong
 * increments), or, if the stale count is 0, produces a spurious instant DONE.
 * The ping-pong pattern is safe only in this order: finish reprogramming the
 * other channel, THEN start the one that chains into it.
 */

#ifndef DMA_H
#define DMA_H

#include <stdint.h>
#include "picorv_soc.h"
#include "delay.h"

/* Can a channel read or write [p, p+bytes)? Inside the mailbox RAM and word
 * aligned, both the start and the length. */
static inline int dma_reachable(const void *p, uint32_t bytes)
{
    uint32_t a = (uint32_t)(uintptr_t)p;
    return ((a | bytes) & 3u) == 0u &&
           a >= MBOX_BASE && bytes <= MBOX_SIZE && (a - MBOX_BASE) <= (MBOX_SIZE - bytes);
}

/* The bus address a channel is given for a buffer: the pointer itself, as the
 * 32-bit address it is on this SoC. (A function so that the host-side tests,
 * where a pointer is 64 bits and the "mailbox" is an array, can say otherwise.) */
static inline uint32_t dma_addr(const void *p)
{
    return (uint32_t)(uintptr_t)p;
}

/* Program a channel and start it: SRC, DST, the word count, then CTRL with START.
 * ctrl is DMA_CTRL_* bits without START. The channel must be idle (a write to a
 * running one is ignored by the hardware, so check dma_busy() if unsure). */
static inline void dma_start(unsigned ch, uint32_t src, uint32_t dst, uint32_t words, uint32_t ctrl)
{
    DMA_Channel_TypeDef *c = &DMA->CH[ch];
    c->SRC  = src;
    c->DST  = dst;
    c->CNT  = words;
    c->CTRL = ctrl | DMA_CTRL_START;
}

static inline uint32_t dma_status(unsigned ch)   { return DMA->CH[ch].STATUS; }
static inline int      dma_busy(unsigned ch)     { return (DMA->CH[ch].STATUS & DMA_STATUS_BUSY) != 0u; }

/* True when the last transfer moved every word and nothing was refused or aborted. */
static inline int dma_succeeded(uint32_t status)
{
    return (status & (DMA_STATUS_DONE | DMA_STATUS_ERR)) == DMA_STATUS_DONE;
}

/* Spin until the channel stops and return its STATUS. Pass the result to
 * dma_succeeded(). For long transfers prefer DMA_CTRL_IRQ_EN and do something
 * useful (or __WFI()) instead of spinning. */
static inline uint32_t dma_wait(unsigned ch)
{
    uint32_t s;
    while ((s = DMA->CH[ch].STATUS) & DMA_STATUS_BUSY)
        ;
    return s;
}

/* Sleep until the channel stops or timeout_ms passes, and return its STATUS:
 * BUSY still set means it timed out (the caller aborts, dma_abort()). The channel
 * must have been started with DMA_CTRL_IRQ_EN. Not a poll and not an interrupt
 * handler: the core halts in waitirq (__WFI), which returns when any interrupt line is
 * pending *whether or not it is unmasked*, and the DMA's line is a level -- high from
 * the channel's finish until INTR is cleared -- so a finish that comes before the
 * sleep is not lost (the line is already up and the waitirq returns at once) and no
 * handler is needed. IRQ8_IRQn is therefore best left masked, as it is after reset;
 * a program that unmasks it with a handler of its own still works (the handler runs,
 * the loop sees the channel stopped).
 *
 * The timeout is the core's own one-shot timer, set and put back the way
 * ipc_sleep_until() (ipc.h) does it: the alarm for the time left, whatever the
 * program had armed re-armed afterwards, late by the sleep and no more -- so a
 * program that depends on its own timer tick must not expect it served while a
 * wait like this sleeps. Other interrupt lines wake it early; the loop re-checks.
 *
 * The finish interrupt is acknowledged here (INTR bit written back), so the line
 * is low for the next transfer. A caller that wants the core for something else
 * between dma_start() and this call simply does it: the transfer runs by itself and
 * the wait returns at once if it is already over. */
static inline uint32_t dma_wait_sleep(unsigned ch, uint32_t timeout_ms)
{
    deadline_t d = deadline_start(timeout_ms);
    uint32_t s;
    for (;;) {
        s = DMA->CH[ch].STATUS;
        if (!(s & DMA_STATUS_BUSY))
            break;
        uint32_t left = deadline_left(d);
        if (!left)
            break;                                   /* timed out */
        uint32_t tm = IRQ_GetEnableIRQ(Timer_IRQn);
        if (tm)
            IRQ_DisableIRQ(Timer_IRQn);              /* the alarm must not dispatch theirs */
        uint32_t prev = Timer_Config(left);          /* the alarm; prev = what was armed before */
        uint32_t pend = __WFI();                     /* waitirq: returns on ANY pending line */
        if (pend & (1u << Timer_IRQn))
            Timer_Config(0);                         /* the alarm fired: off again */
        else
            Timer_Config(prev);                      /* not ours: their countdown continues */
        if (tm)
            IRQ_EnableIRQ(Timer_IRQn);
    }
    DMA->INTR = 1u << ch;                            /* acknowledge: W1C, drops the level */
    return s;
}

/* Stop a running channel at the next word boundary (STATUS.ERR). It is not
 * instant: the word in flight finishes first, so wait for BUSY to drop. */
static inline void dma_abort(unsigned ch)
{
    DMA->CH[ch].CTRL = DMA_CTRL_ABORT;
}

/* The pending finish interrupts of all channels, and clearing some. A handler
 * clears only the channels its own core started. */
static inline uint32_t dma_intr(void)                 { return DMA->INTR; }
static inline void     dma_intr_clear(uint32_t mask)  { DMA->INTR = mask; }

#endif /* DMA_H */
