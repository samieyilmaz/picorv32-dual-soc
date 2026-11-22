/* Busy-wait timing off the cycle counter (core_picorv32.h, via
 * picorv_soc.h), shared by every driver/example that needs to hold for a
 * fixed time or poll with a timeout, with no timer IRQ set up. Header-
 * only, static inline: same split as gpio_out.h/i2c.h, nothing loop-heavy
 * enough to earn a delay.c.
 *
 * There is only one clock source on this SoC, SYS_CLK_HZ, so a free
 * function/struct is all any of this needs. ms stays well under the
 * ~85 s wrap period at 50 MHz for any delay or timeout a caller actually
 * asks for; unsigned subtraction on the wrapping counter handles that
 * wraparound correctly either way.
 */

#ifndef DELAY_H
#define DELAY_H

#include <stdint.h>
#include "picorv_soc.h"

/* A fixed point in time, expressed as a cycle count already elapsed and a
 * budget in cycles -- for a poll loop that must give up after a timeout
 * instead of just busy-waiting unconditionally (delay_ms() below), e.g.
 * sdspi.c's wait_ready()/wait_token(). */
typedef struct {
    uint32_t start;
    uint32_t cycles;
} deadline_t;

static inline deadline_t deadline_start(uint32_t ms)
{
    deadline_t d = { __picorv32_rdcycle(), ms * (SYS_CLK_HZ / 1000u) };
    return d;
}

/* Same idea as deadline_start(), but the budget is already a raw cycle
 * count rather than milliseconds -- for a caller reasoning in exact clock
 * cycles instead (e.g. fw/boot/boot.c's UART frame-idle/sync timeouts). */
static inline deadline_t deadline_start_cycles(uint32_t cycles)
{
    deadline_t d = { __picorv32_rdcycle(), cycles };
    return d;
}

static inline int deadline_expired(deadline_t d)
{
    return (__picorv32_rdcycle() - d.start) >= d.cycles;
}

/* Cycles still left before the deadline expires: 0 once it has. What a
 * caller needs when the deadline is not just a check but a countdown to
 * arm something with -- ipc.h's waiting calls arm the core's one-shot
 * timer with it as their timeout alarm. */
static inline uint32_t deadline_left(deadline_t d)
{
    uint32_t gone = __picorv32_rdcycle() - d.start;
    return (gone >= d.cycles) ? 0u : d.cycles - gone;
}

static inline void delay_ms(uint32_t ms)
{
    deadline_t d = deadline_start(ms);

    while (!deadline_expired(d)) {
        /* busy wait */
    }
}

#endif /* DELAY_H */
