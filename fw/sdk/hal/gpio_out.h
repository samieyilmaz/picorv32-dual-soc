/* Driver for the gpio_out blocks in rtl/gpio_out.v -- JA.gpio in
 * picorv_soc.h (JA_GPIO_BASE) is the display instance (a display's DC/RST
 * control pins, moved out of spi_master.v's CTRL register since they are
 * plain GPIO, not SPI protocol). Header-only, static inline: no separate
 * .c, same split as gpio_in.h.
 *
 * A gpio_pin_t names one bit of one block -- caller-built, no registry --
 * so a driver like st7789.c can hold a small handle per pin instead of
 * poking a specific TypeDef/bit pair inline at every call site. JA (the
 * combined SPI+GPIO handle for Pmod JA, picorv_soc.h) is a compound
 * literal, not a constant expression, so a handle built from JA.gpio must
 * be a macro evaluated at each call site (inside a function), not a
 * file-scope `static const` -- see st7789.c:
 *
 *   #define K_DC ((gpio_pin_t){ JA.gpio, DISP_GPIO_DC })
 *   gpio_pin_set(K_DC);
 */

#ifndef GPIO_OUT_H
#define GPIO_OUT_H

#include <stdint.h>
#include "picorv_soc.h"

typedef struct {
    GPIO_TypeDef *port;
    uint32_t      mask;
} gpio_pin_t;

/* One bus write each (OUT_SET / OUT_CLR, rtl/gpio_out.v), not a
 * read-modify-write of OUT: with two cores on one block (the LEDs, say), a
 * read-modify-write can overwrite the other core's change to another pin. */
static inline void gpio_pin_set(gpio_pin_t pin)
{
    pin.port->OUT_SET = pin.mask;
}

static inline void gpio_pin_clear(gpio_pin_t pin)
{
    pin.port->OUT_CLR = pin.mask;
}

static inline void gpio_pin_write(gpio_pin_t pin, int level)
{
    if (level)
        gpio_pin_set(pin);
    else
        gpio_pin_clear(pin);
}

#endif /* GPIO_OUT_H */
