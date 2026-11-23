/**
 * @file gpio_out.h
 * @brief Single-pin output control for the gpio_out blocks.
 *
 * A #gpio_pin_t names one bit of one block. Build it where you use it; there
 * is no registry. Each call below is a single bus write (set or clear), never
 * a read-modify-write, so two cores driving different pins of the same block
 * cannot undo each other.
 *
 * `JA.gpio` (picorv_soc.h) is a compound literal, not a constant expression,
 * so a pin built from it cannot be a file-scope `static const`. Make it a
 * macro that is expanded inside a function:
 *
 * @code
 * #define K_DC ((gpio_pin_t){ JA.gpio, DISP_GPIO_DC })
 * gpio_pin_set(K_DC);
 * @endcode
 */

#ifndef GPIO_OUT_H
#define GPIO_OUT_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/** One output pin: a block and a single-bit mask within it. */
typedef struct {
    GPIO_TypeDef *port;  /**< Block the pin belongs to. */
    uint32_t      mask;  /**< Bit of the pin within the block's OUT register. */
} gpio_pin_t;

/**
 * @brief Drive a pin high.
 * @param pin Pin to drive.
 */
static inline void gpio_pin_set(gpio_pin_t pin)
{
    /* One bus write each (OUT_SET / OUT_CLR, rtl/gpio_out.v), not a
     * read-modify-write of OUT: with two cores on one block (the LEDs, say), a
     * read-modify-write can overwrite the other core's change to another pin. */
    pin.port->OUT_SET = pin.mask;
}

/**
 * @brief Drive a pin low.
 * @param pin Pin to drive.
 */
static inline void gpio_pin_clear(gpio_pin_t pin)
{
    pin.port->OUT_CLR = pin.mask;
}

/**
 * @brief Drive a pin to a level.
 * @param pin   Pin to drive.
 * @param level Nonzero = high, 0 = low.
 */
static inline void gpio_pin_write(gpio_pin_t pin, int level)
{
    if (level)
        gpio_pin_set(pin);
    else
        gpio_pin_clear(pin);
}

#endif /* GPIO_OUT_H */
