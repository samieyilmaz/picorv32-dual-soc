/* How the dualcore test programs report: the result goes to the LEDs, where
 * the testbench (sim/soc/tb_dual.v) and a person at the board both read it.
 * Shared by every test in this directory; each is still its own program. */

#ifndef LED_REPORT_H
#define LED_REPORT_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/* Put a value on the LEDs. */
static inline void show(uint32_t v)
{
    LED->OUT = v;
}

/* Stop at the first failed check: the LEDs then show 0xE000 | the number of
 * the check, and the core parks. */
static inline void fail(unsigned n)
{
    show(0xE000u | n);
    for (;;)
        ;
}

#endif /* LED_REPORT_H */
