/* Host-test stand-in for fw/sdk/hal/delay.h: the same deadline_t API,
 * running off the mock cycle counter in picorv_soc.h. */
#ifndef DELAY_H
#define DELAY_H
#include <stdint.h>
#include "picorv_soc.h"

typedef struct {
    uint32_t start;
    uint32_t cycles;
} deadline_t;

static inline deadline_t deadline_start(uint32_t ms)
{
    deadline_t d = { __picorv32_rdcycle(), ms * (SYS_CLK_HZ / 1000u) };
    return d;
}

static inline int deadline_expired(deadline_t d)
{
    return (__picorv32_rdcycle() - d.start) >= d.cycles;
}

static inline void delay_ms(uint32_t ms)
{
    deadline_t d = deadline_start(ms);
    while (!deadline_expired(d)) {
    }
}
#endif
