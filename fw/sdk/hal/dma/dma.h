/**
 * @file dma.h
 * @brief DMA driver: four channels that move 32-bit words between memory and
 *        the SPI blocks' FIFOs while the core does something else.
 *
 * @section dma_reach What a channel can reach
 * Only the mailbox RAM (`MBOX_BASE`, the firmware's `.shared` / `.shared_bss`
 * sections) and the two SPI blocks' TXW/RXW registers. A core's private RAM,
 * its heap and the flash are not on the engine's bus, so a buffer a channel
 * reads or fills must live in shared memory. Use dma_reachable() to test a
 * buffer before choosing the DMA path over a CPU loop. Transfers are whole
 * 32-bit words at word-aligned addresses.
 *
 * @section dma_auth Whose authority
 * A channel acts for the core that started it, with that core's peripheral
 * ownership (see ipc.h). A channel started by a core that may not use SPI1
 * cannot reach SPI1 either: the access is refused, the channel stops with
 * #DMA_STATUS_ERR and nothing reaches the peripheral. No bus fault is raised.
 * The finish interrupt (#DMA_CTRL_IRQ_EN) goes to the core that started the
 * channel.
 *
 * @section dma_send Sending a buffer to the display
 * @code
 * gpio_pin_set(K_DC); spi_cs_select(JA.spi);
 * dma_start(1, (uint32_t)buf, SPI_TXW_ADDR, words,
 *           DMA_CTRL_SRC_INC | DMA_CTRL_TREQ(DMA_TREQ_JA_TX));
 * dma_wait(1);                    // the last word is only QUEUED when this returns
 * while (spi_status(JA.spi) & SPI_STAT_BUSY) ;   // ... and now it has been shifted out
 * spi_cs_deselect(JA.spi);
 * @endcode
 *
 * TXW and RXW are fixed addresses, so set #DMA_CTRL_SRC_INC or
 * #DMA_CTRL_DST_INC only for the memory side.
 *
 * @section dma_rules Rules
 * - **One user per FIFO.** While a channel uses a block's FIFO, nothing else
 *   (the CPU, another channel) may use that FIFO.
 * - **Always pace a FIFO register.** A channel whose source or destination is
 *   TXW/RXW must set a data request with DMA_CTRL_TREQ(). Without one, an RXW
 *   read on an empty FIFO waits for bytes that may never come and stalls
 *   every channel; dma_abort() cannot recover it.
 * - **Configure only while idle.** Writes to a running channel are ignored.
 *
 * @section dma_chain Chaining
 * #DMA_CTRL_CHAIN_EN with DMA_CTRL_CHAIN_TO() starts another channel when
 * this one finishes cleanly. The engine copies no configuration: the target
 * starts as it stands at that moment. It must therefore be completely
 * programmed (SRC, DST, CNT and CTRL) *before* the chaining channel can
 * finish. Otherwise it starts with the new count and the old CTRL, or, if the
 * old count is 0, finishes instantly with a spurious DONE. For a ping-pong,
 * finish programming the other channel first, then start the one that chains
 * into it.
 */

#ifndef DMA_H
#define DMA_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/**
 * @brief Test whether a channel can read or write a buffer.
 * @param p     Start of the buffer.
 * @param bytes Length of the buffer in bytes.
 * @return Nonzero if the whole buffer lies inside the mailbox RAM and both
 *         the address and the length are word aligned.
 */
int dma_reachable(const void *p, uint32_t bytes);

/**
 * @brief Bus address to give a channel for a buffer.
 * @param p Pointer into a buffer.
 * @return The pointer as the 32-bit address it is on this SoC.
 */
static inline uint32_t dma_addr(const void *p)
{
    /* A function rather than a cast at the call sites so that the host-side
     * tests, where a pointer is 64 bits and the "mailbox" is an array, can say
     * otherwise (sim/sdcard/host/hal/dma/dma.h). */
    return (uint32_t)(uintptr_t)p;
}

/**
 * @brief Program a channel and start it.
 *
 * The channel must be idle: the hardware ignores writes to a running one, so
 * check dma_busy() if unsure.
 *
 * @param ch    Channel number, 0..3.
 * @param src   Source bus address, word aligned.
 * @param dst   Destination bus address, word aligned.
 * @param words Number of 32-bit words to move. 0 finishes at once.
 * @param ctrl  DMA_CTRL_* bits (increments, data request, interrupt, chaining)
 *              without #DMA_CTRL_START; this function adds it.
 */
void dma_start(unsigned ch, uint32_t src, uint32_t dst, uint32_t words, uint32_t ctrl);

/**
 * @brief Read a channel's status register.
 * @param ch Channel number, 0..3.
 * @return The STATUS register: #DMA_STATUS_BUSY, #DMA_STATUS_DONE,
 *         #DMA_STATUS_ERR. DONE and ERR stay set until the next start.
 */
static inline uint32_t dma_status(unsigned ch)
{
    return DMA->CH[ch].STATUS;
}

/**
 * @brief Test whether a channel is running.
 * @param ch Channel number, 0..3.
 * @return Nonzero while the channel is moving words.
 */
static inline int dma_busy(unsigned ch)
{
    return (DMA->CH[ch].STATUS & DMA_STATUS_BUSY) != 0u;
}

/**
 * @brief Test a status value for a clean finish.
 * @param status Value returned by dma_status(), dma_wait() or
 *               dma_wait_sleep().
 * @return Nonzero if every word was moved and nothing was refused or aborted.
 */
static inline int dma_succeeded(uint32_t status)
{
    return (status & (DMA_STATUS_DONE | DMA_STATUS_ERR)) == DMA_STATUS_DONE;
}

/**
 * @brief Spin until a channel stops.
 *
 * For long transfers prefer #DMA_CTRL_IRQ_EN with dma_wait_sleep(), or do
 * other work and call this later.
 *
 * @param ch Channel number, 0..3.
 * @return The channel's STATUS; pass it to dma_succeeded().
 */
uint32_t dma_wait(unsigned ch);

/**
 * @brief Sleep until a channel stops or a timeout passes.
 *
 * The channel must have been started with #DMA_CTRL_IRQ_EN. The core halts
 * instead of polling, and wakes when the channel finishes. No interrupt
 * handler is needed, and a finish that happens before the sleep is not lost.
 * The finish interrupt is acknowledged here, ready for the next transfer. If
 * the transfer is already over, this returns at once.
 *
 * Any other interrupt also wakes the core early; the wait then continues.
 * The core's one-shot timer is used for the timeout and put back afterwards,
 * so a program that depends on its own timer tick must not expect it served
 * while this call sleeps. Leave the DMA interrupt (`IRQ8_IRQn`) masked, as it
 * is after reset.
 *
 * @param ch         Channel number, 0..3.
 * @param timeout_ms Longest time to wait, in milliseconds.
 * @return The channel's STATUS. #DMA_STATUS_BUSY still set means the wait
 *         timed out; call dma_abort() if the transfer must stop.
 */
uint32_t dma_wait_sleep(unsigned ch, uint32_t timeout_ms);

/**
 * @brief Sleep until a channel stops, aborting it if the timeout passes.
 *
 * dma_wait_sleep() followed by what every caller does on a timeout: abort the
 * channel, wait for it to stop, and acknowledge the abort's interrupt. The
 * channel must have been started with #DMA_CTRL_IRQ_EN.
 *
 * @param ch         Channel number, 0..3.
 * @param timeout_ms Longest time to wait, in milliseconds.
 * @return The channel's final STATUS (never BUSY): pass it to
 *         dma_succeeded().
 */
uint32_t dma_wait_sleep_or_abort(unsigned ch, uint32_t timeout_ms);

/**
 * @brief Stop a running channel at the next word boundary.
 *
 * The channel ends with #DMA_STATUS_ERR. The word in flight finishes first,
 * so wait for BUSY to clear (dma_wait()) before reusing the buffer.
 *
 * @param ch Channel number, 0..3.
 */
void dma_abort(unsigned ch);

/**
 * @brief Read the pending finish interrupts of all channels.
 * @return One bit per channel, set when it finished with #DMA_CTRL_IRQ_EN.
 */
static inline uint32_t dma_intr(void)
{
    return DMA->INTR;
}

/**
 * @brief Clear pending finish interrupts.
 *
 * An interrupt handler should clear only the channels its own core started.
 *
 * @param mask Channels to clear, one bit per channel.
 */
static inline void dma_intr_clear(uint32_t mask)
{
    DMA->INTR = mask;
}

#endif /* DMA_H */
