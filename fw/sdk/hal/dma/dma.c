/* Driver for the DMA engine (rtl/dma/dma.v, docs/dma-design.md): four channels
 * that move 32-bit words between memory and the SPI blocks' FIFOs while the
 * core does something else. Thin wrappers over DMA_TypeDef (picorv_soc.h),
 * the same shape as spi.c.
 *
 * What a channel can reach. Only the mailbox RAM (MBOX_BASE..+MBOX_SIZE, the
 * firmware's .shared/.shared_bss) and the two SPI blocks' registers. A core's
 * private RAM, its heap and the flash are not on the engine's bus at all, so
 * a buffer a channel is to read or fill must live in shared memory --
 * dma_reachable() is the test a driver makes before choosing the DMA path
 * over its CPU loop.
 *
 * Whose authority. A channel acts for the core that started it, with that
 * core's peripheral ownership (ipc.h): a channel started by a core that may
 * not use SPI1 cannot reach SPI1 either; the access is refused, the channel
 * stops with DMA_STATUS_ERR and nothing reaches the peripheral. It never
 * raises a bus fault. Its finish interrupt, DMA_CTRL_IRQ_EN, is IRQ8_IRQn of
 * the starting core.
 *
 * (TXW/RXW are fixed addresses, so the channel sets SRC_INC or DST_INC only
 * for the memory side.) While a channel uses a FIFO nothing else -- the CPU,
 * another channel -- may: a data request that was up when a word started is
 * what keeps the engine from ever stalling the bus on the peripheral.
 *
 * Chaining (DMA_CTRL_CHAIN_TO). A channel that finishes can start another,
 * but the engine copies no configuration: it fires the target's START
 * register as it stands at the finishing word. A chained-to channel must
 * therefore be FULLY programmed (SRC, DST, CNT and CTRL) BEFORE the chaining
 * channel can finish -- a chain that lands while you are mid-way through
 * reprogramming the target starts it with the new count and the stale CTRL
 * (wrong pacing, wrong increments), or, if the stale count is 0, produces a
 * spurious instant DONE. The ping-pong pattern is safe only in this order:
 * finish reprogramming the other channel, THEN start the one that chains
 * into it.
 */

#include "hal/dma/dma.h"
#include "hal/delay/delay.h"

/* Inside the mailbox RAM and word aligned, both the start and the length.
 * The last comparison is written as a subtraction so that a + bytes cannot
 * wrap around the 32-bit address space. */
int dma_reachable(const void *p, uint32_t bytes)
{
    uint32_t a = (uint32_t)(uintptr_t)p;
    return ((a | bytes) & 3u) == 0u &&
           a >= MBOX_BASE && bytes <= MBOX_SIZE && (a - MBOX_BASE) <= (MBOX_SIZE - bytes);
}

/* SRC, DST, the word count, then CTRL with START -- START last, because the
 * engine reads the other three the moment it sees it. */
void dma_start(unsigned ch, uint32_t src, uint32_t dst, uint32_t words, uint32_t ctrl)
{
    DMA_Channel_TypeDef *c = &DMA->CH[ch];
    c->SRC  = src;
    c->DST  = dst;
    c->CNT  = words;
    c->CTRL = ctrl | DMA_CTRL_START;
}

uint32_t dma_wait(unsigned ch)
{
    uint32_t s;
    while ((s = DMA->CH[ch].STATUS) & DMA_STATUS_BUSY)
        ;
    return s;
}

/* Not a poll and not an interrupt handler: the core halts in waitirq
 * (__WFI), which returns when any interrupt line is pending *whether or not
 * it is unmasked*, and the DMA's line is a level -- high from the channel's
 * finish until INTR is cleared -- so a finish that comes before the sleep is
 * not lost (the line is already up and the waitirq returns at once) and no
 * handler is needed. IRQ8_IRQn is therefore best left masked, as it is after
 * reset; a program that unmasks it with a handler of its own still works
 * (the handler runs, the loop sees the channel stopped).
 *
 * The timeout is the core's own one-shot timer, which deadline_sleep()
 * (hal/delay/delay.c) sets and puts back: so a program that depends on its
 * own timer tick must not expect it served while a wait like this sleeps.
 * Other interrupt lines wake it early; the loop re-checks.
 *
 * The finish interrupt is acknowledged here (INTR bit written back), so the
 * line is low for the next transfer. A caller that wants the core for
 * something else between dma_start() and this call simply does it: the
 * transfer runs by itself and the wait returns at once if it is already
 * over. */
uint32_t dma_wait_sleep(unsigned ch, uint32_t timeout_ms)
{
    deadline_t d = deadline_start(timeout_ms);
    uint32_t s;
    for (;;) {
        s = DMA->CH[ch].STATUS;
        if (!(s & DMA_STATUS_BUSY))
            break;
        if (deadline_expired(d))
            break;                                   /* timed out */
        deadline_sleep(d);                           /* any pending line wakes it: re-check */
    }
    DMA->INTR = 1u << ch;                            /* acknowledge: W1C, drops the level */
    return s;
}

/* An abort is a finish too, so its interrupt is acknowledged as well, or the
 * level line would stay up and the next dma_wait_sleep() would return at
 * once. */
uint32_t dma_wait_sleep_or_abort(unsigned ch, uint32_t timeout_ms)
{
    uint32_t st = dma_wait_sleep(ch, timeout_ms);
    if (st & DMA_STATUS_BUSY) {
        dma_abort(ch);
        st = dma_wait(ch);
        dma_intr_clear(1u << ch);
    }
    return st;
}

/* Not instant: the engine stops at the next word boundary, so the word in
 * flight finishes first and the caller waits for BUSY to drop. */
void dma_abort(unsigned ch)
{
    DMA->CH[ch].CTRL = DMA_CTRL_ABORT;
}
