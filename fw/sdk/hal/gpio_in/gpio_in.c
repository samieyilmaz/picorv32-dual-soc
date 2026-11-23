/* Driver for the gpio_in blocks in rtl/gpio_in.v -- SWITCH and BUTTON in
 * picorv_soc.h are the two instances.
 *
 * The block's IRQ line is level-sensitive (|PEND, rtl/soc.v LATCHED_IRQ =
 * 0x7): a handler MUST clear the PEND bits it services (gpioin_clear(),
 * or a direct PEND write). An uncleared bit keeps the line asserted, so
 * the core re-enters the handler immediately after retirq -- not a
 * one-shot spurious interrupt, but an infinite one.
 */

#include "hal/gpio_in/gpio_in.h"

/* Rewrite the 2-bit CFG field of every pin set in mask to mode
 * (GPIOIN_EDGE_*). Pins 0..15 only; shifts, no multiply/divide. */
void gpioin_set_edge(GPIOIN_TypeDef *p, uint32_t mask, uint32_t mode)
{
    uint32_t cfg = p->CFG;
    for (uint32_t i = 0; i < 16u; i++) {
        if (mask & (1u << i)) {
            uint32_t shift = i << 1;
            cfg &= ~(3u << shift);
            cfg |= (mode & 3u) << shift;
        }
    }
    p->CFG = cfg;
}
