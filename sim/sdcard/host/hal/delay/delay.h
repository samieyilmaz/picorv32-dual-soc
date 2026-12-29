/* Host-test stand-in for fw/sdk/hal/delay/delay.h: the same deadline_t API,
 * running off the mock cycle counter in picorv_soc.h. Mirrors the whole
 * real header -- deadline_start_cycles()/deadline_left() included -- so
 * anything that compiles against fw/sdk/hal/delay/delay.h compiles unchanged
 * against this one (ipc.h and dma.h lean on deadline_left()).
 *
 * The mock counter's wrap and granularity are whatever picorv_soc.h says:
 * timings are not calibrated on the host, they are only checked for
 * ordering (expired or not, left or none). */
#ifndef DELAY_H
#define DELAY_H
#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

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

/* Same idea as deadline_start(), but the budget is already a raw cycle
 * count rather than milliseconds -- same as the real header. */
static inline deadline_t deadline_start_cycles(uint32_t cycles)
{
    deadline_t d = { __picorv32_rdcycle(), cycles };
    return d;
}

/* Cycles still left before the deadline expires: 0 once it has. */
static inline uint32_t deadline_left(deadline_t d)
{
    uint32_t gone = __picorv32_rdcycle() - d.start;
    return (gone >= d.cycles) ? 0u : d.cycles - gone;
}

static inline void delay_ms(uint32_t ms)
{
    deadline_t d = deadline_start(ms);
    while (!deadline_expired(d)) {
    }
}
#endif
