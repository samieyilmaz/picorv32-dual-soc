/* Driver for the gpio_out blocks in rtl/gpio_out.v -- JA.gpio in
 * picorv_soc.h (JA_GPIO_BASE) is the display instance (a display's DC/RST
 * control pins, moved out of spi_master.v's CTRL register since they are
 * plain GPIO, not SPI protocol).
 *
 * A gpio_pin_t names one bit of one block -- caller-built, no registry --
 * so a driver like st7789.c can hold a small handle per pin instead of
 * poking a specific TypeDef/bit pair inline at every call site. JA (the
 * combined SPI+GPIO handle for Pmod JA, picorv_soc.h) is a compound
 * literal, not a constant expression, so a handle built from JA.gpio must
 * be a macro evaluated at each call site (inside a function), not a
 * file-scope `static const` -- see st7789.c.
 */

#include "hal/gpio_out/gpio_out.h"
