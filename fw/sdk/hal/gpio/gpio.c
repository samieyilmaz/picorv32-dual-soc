/* Driver for the GPIO blocks in rtl/gpio/gpio.v -- LED, SWITCH, BUTTON, JA.gpio and
 * in picorv_soc.h are all instances of the one block, so there is one
 * driver. The register map and the reasons behind it are in rtl/gpio/gpio.v's
 * header; the hot operations (read, write, set, clear, toggle, the pending
 * flags) are single register accesses and live in gpio.h as inline functions.
 * What is here is configuration, which runs once.
 */

#include "hal/gpio/gpio.h"

/* DIR_SET / DIR_CLR are atomic like OUT_SET / OUT_CLR: two cores changing the
 * direction of different pins of one block never undo each other. A pin the
 * block cannot drive (OE_MASK in rtl/gpio/gpio.v) ignores DIR_SET, so asking for an
 * output on a switch is harmless. */
void gpio_port_dir(GPIO_TypeDef *p, uint32_t mask, gpio_dir_t dir)
{
    if (dir == GPIO_OUT)
        p->DIR_SET = mask;
    else
        p->DIR_CLR = mask;
}

/* The two enables are separate registers (rising, falling), so a mode is two
 * read-modify-writes. They are set up once, before the interrupt is unmasked,
 * so the non-atomic update is not a problem in practice. Pins outside mask
 * keep their setting. */
void gpio_port_irq_config(GPIO_TypeDef *p, uint32_t mask, uint32_t mode)
{
    uint32_t rise = p->IRQ_RISE;
    uint32_t fall = p->IRQ_FALL;

    rise = (mode & GPIO_EDGE_RISING)  ? (rise | mask) : (rise & ~mask);
    fall = (mode & GPIO_EDGE_FALLING) ? (fall | mask) : (fall & ~mask);

    p->IRQ_RISE = rise;
    p->IRQ_FALL = fall;
}

void gpio_pin_mode(gpio_pin_t pin, gpio_dir_t dir)
{
    gpio_port_dir(pin.port, pin.mask, dir);
}
