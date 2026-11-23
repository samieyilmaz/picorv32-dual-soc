/**
 * @file gpio_in.h
 * @brief Debounced inputs with edge interrupts: the SWITCH and BUTTON blocks.
 *
 * SWITCH and BUTTON (picorv_soc.h) are two instances of the same block; every
 * function takes the instance to operate on.
 *
 * The interrupt line of each block is level-sensitive: it stays asserted
 * while any PEND bit is set. An interrupt handler MUST clear the bits it
 * services with gpioin_clear(), otherwise the core re-enters the handler
 * immediately and forever.
 */

#ifndef GPIO_IN_H
#define GPIO_IN_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/**
 * @brief Read the debounced input levels.
 * @param p Block instance, SWITCH or BUTTON.
 * @return One bit per pin, 1 = high.
 */
static inline uint32_t gpioin_read(GPIOIN_TypeDef *p)
{
    return p->DATA;
}

/**
 * @brief Choose which edges raise an interrupt for a set of pins.
 * @param p    Block instance, SWITCH or BUTTON.
 * @param mask Pins to configure, one bit per pin. Only pins 0..15 exist.
 * @param mode One of the GPIOIN_EDGE_* values. Applied to every pin in
 *             @p mask; pins outside @p mask keep their setting.
 */
void gpioin_set_edge(GPIOIN_TypeDef *p, uint32_t mask, uint32_t mode);

/**
 * @brief Read the pending edge flags.
 * @param p Block instance, SWITCH or BUTTON.
 * @return One bit per pin, 1 = an edge was seen and not yet cleared.
 */
static inline uint32_t gpioin_pending(GPIOIN_TypeDef *p)
{
    return p->PEND;
}

/**
 * @brief Clear pending edge flags.
 * @param p    Block instance, SWITCH or BUTTON.
 * @param mask Flags to clear, one bit per pin. Other flags are untouched.
 */
static inline void gpioin_clear(GPIOIN_TypeDef *p, uint32_t mask)
{
    /* Write-1-to-clear: only bits set in mask are cleared. */
    p->PEND = mask;
}

#endif /* GPIO_IN_H */
