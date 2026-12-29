/**
 * @file gpio.h
 * @brief Driver for every general-purpose I/O block: LEDs, switches, buttons
 *        and the display's DC/RST pins.
 *
 * One driver for all of them, because the hardware is one block
 * (rtl/gpio/gpio.v): `LED`, `SWITCH`, `BUTTON` and `JA.gpio` (picorv_soc.h) are all a
 * `GPIO_TypeDef *`. They differ only in what the pins can do: an LED or a
 * display pin can only be an output, a switch or a button only an input (and
 * both are debounced). The block lets a pin be either, chosen at run time with
 * gpio_port_dir() / gpio_pin_mode(); asking a pad that is input-only on the
 * board to become an output is ignored by the hardware.
 *
 * Two ways to name pins:
 * - a **port** and a mask (`gpio_port_*`): many pins at once, one bit per pin;
 * - a **pin** (#gpio_pin_t, `gpio_pin_*`): one pin, built where you use it.
 *
 * Writes are single bus writes to set/clear/toggle registers, never a
 * read-modify-write of the output latch, so two cores driving different pins of
 * the same block never undo each other.
 *
 * `JA` (the combined SPI + GPIO handle for Pmod JA, picorv_soc.h) is a compound
 * literal, not a constant expression, so a pin built from `JA.gpio` cannot be a
 * file-scope `static const`. Make it a macro expanded inside a function:
 *
 * @code
 * #define K_DC ((gpio_pin_t){ JA.gpio, DISP_GPIO_DC })
 * gpio_pin_set(K_DC);
 * @endcode
 *
 * The interrupt line of a block is a level: it stays high while any pending
 * flag is set. A handler MUST clear the flags it services with
 * gpio_port_irq_clear(), otherwise the core re-enters the handler immediately
 * and forever.
 */

#ifndef GPIO_H
#define GPIO_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/** Direction of a pin. */
typedef enum {
    GPIO_IN  = 0,   /**< Input (high impedance). */
    GPIO_OUT = 1,   /**< Output. */
} gpio_dir_t;

/** One pin: a block and a single-bit mask within it. */
typedef struct {
    GPIO_TypeDef *port;  /**< Block the pin belongs to. */
    uint32_t      mask;  /**< Bit of the pin in the block's registers. */
} gpio_pin_t;

/* ---- ports: many pins at once -------------------------------------------- */

/**
 * @brief Make a set of pins inputs or outputs.
 *
 * Pins that cannot drive (a switch, an LED's input side) keep their direction:
 * asking for #GPIO_OUT on them has no effect.
 *
 * @param p    Block.
 * @param mask Pins to change, one bit per pin. Other pins keep their direction.
 * @param dir  #GPIO_IN or #GPIO_OUT.
 */
void gpio_port_dir(GPIO_TypeDef *p, uint32_t mask, gpio_dir_t dir);

/**
 * @brief Read the pin levels.
 * @param p Block.
 * @return One bit per pin, 1 = high. Output pins read back as driven.
 */
static inline uint32_t gpio_port_read(GPIO_TypeDef *p)
{
    return p->IN;
}

/**
 * @brief Set the output latch of all pins at once.
 * @param p     Block.
 * @param value One bit per pin. Only output pins show it on the pad.
 */
static inline void gpio_port_write(GPIO_TypeDef *p, uint32_t value)
{
    p->OUT = value;
}

/**
 * @brief Drive a set of pins high, leaving the others alone.
 * @param p    Block.
 * @param mask Pins to drive high, one bit per pin.
 */
static inline void gpio_port_set(GPIO_TypeDef *p, uint32_t mask)
{
    p->OUT_SET = mask;
}

/**
 * @brief Drive a set of pins low, leaving the others alone.
 * @param p    Block.
 * @param mask Pins to drive low, one bit per pin.
 */
static inline void gpio_port_clear(GPIO_TypeDef *p, uint32_t mask)
{
    p->OUT_CLR = mask;
}

/**
 * @brief Invert a set of pins, leaving the others alone.
 * @param p    Block.
 * @param mask Pins to invert, one bit per pin.
 */
static inline void gpio_port_toggle(GPIO_TypeDef *p, uint32_t mask)
{
    p->OUT_XOR = mask;
}

/**
 * @brief Choose which edges of a set of pins raise the block's interrupt.
 * @param p    Block.
 * @param mask Pins to configure, one bit per pin. Other pins keep their setting.
 * @param mode One of the `GPIO_EDGE_*` values (picorv_soc.h).
 */
void gpio_port_irq_config(GPIO_TypeDef *p, uint32_t mask, uint32_t mode);

/**
 * @brief Read the pending edge flags.
 * @param p Block.
 * @return One bit per pin, 1 = an edge was seen and not yet cleared.
 */
static inline uint32_t gpio_port_irq_pending(GPIO_TypeDef *p)
{
    return p->IRQ_PEND;
}

/**
 * @brief Clear pending edge flags.
 * @param p    Block.
 * @param mask Flags to clear, one bit per pin. Other flags are untouched.
 */
static inline void gpio_port_irq_clear(GPIO_TypeDef *p, uint32_t mask)
{
    p->IRQ_PEND = mask;   /* write 1 to clear: only the bits in mask */
}

/* ---- pins: one pin -------------------------------------------------------- */

/**
 * @brief Make one pin an input or an output.
 * @param pin Pin to configure.
 * @param dir #GPIO_IN or #GPIO_OUT.
 */
void gpio_pin_mode(gpio_pin_t pin, gpio_dir_t dir);

/**
 * @brief Drive a pin high.
 * @param pin Pin to drive.
 */
static inline void gpio_pin_set(gpio_pin_t pin)
{
    pin.port->OUT_SET = pin.mask;   /* one bus write, not a read-modify-write of OUT */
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

/**
 * @brief Invert a pin.
 * @param pin Pin to invert.
 */
static inline void gpio_pin_toggle(gpio_pin_t pin)
{
    pin.port->OUT_XOR = pin.mask;
}

/**
 * @brief Read a pin.
 * @param pin Pin to read.
 * @return 1 if the pin is high, 0 if it is low.
 */
static inline int gpio_pin_read(gpio_pin_t pin)
{
    return (pin.port->IN & pin.mask) != 0u;
}

#endif /* GPIO_H */
