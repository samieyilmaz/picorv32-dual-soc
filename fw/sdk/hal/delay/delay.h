/**
 * @file delay.h
 * @brief Busy-wait delays and timeouts based on the cycle counter.
 *
 * No timer interrupt is needed. Durations are limited by the 32-bit cycle
 * counter, which wraps after about 85 s at 50 MHz; any delay or timeout
 * shorter than that is measured correctly.
 */

#ifndef DELAY_H
#define DELAY_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/**
 * @brief A point in time with a budget, for poll loops that must give up.
 *
 * Create one with deadline_start() or deadline_start_cycles(), then test it
 * with deadline_expired() or deadline_left(). Treat the fields as opaque.
 */
typedef struct {
    uint32_t start;   /**< Cycle counter value when the deadline was created. */
    uint32_t cycles;  /**< Budget in clock cycles. */
} deadline_t;

/**
 * @brief Start a deadline that expires after a number of milliseconds.
 * @param ms Budget in milliseconds.
 */
static inline deadline_t deadline_start(uint32_t ms)
{
    /* A deadline is a cycle count already elapsed and a budget in cycles -- for
     * a poll loop that must give up after a timeout instead of just
     * busy-waiting unconditionally (delay_ms() below), e.g. sdspi.c's
     * wait_ready()/wait_token(). */
    deadline_t d = { __picorv32_rdcycle(), ms * (SYS_CLK_HZ / 1000u) };
    return d;
}

/**
 * @brief Start a deadline that expires after a number of clock cycles.
 * @param cycles Budget in clock cycles.
 */
static inline deadline_t deadline_start_cycles(uint32_t cycles)
{
    /* Same idea as deadline_start(), but the budget is already a raw cycle
     * count rather than milliseconds -- for a caller reasoning in exact clock
     * cycles instead (e.g. rtl/boot/bootfsm.v's UART frame-idle/sync timeouts). */
    deadline_t d = { __picorv32_rdcycle(), cycles };
    return d;
}

/**
 * @brief Test whether a deadline has passed.
 * @param d Deadline from deadline_start() or deadline_start_cycles().
 * @return Nonzero once the budget has elapsed.
 */
static inline int deadline_expired(deadline_t d)
{
    return (__picorv32_rdcycle() - d.start) >= d.cycles;
}

/**
 * @brief Cycles remaining before a deadline expires.
 * @param d Deadline from deadline_start() or deadline_start_cycles().
 * @return Remaining cycles, or 0 once the deadline has expired.
 */
static inline uint32_t deadline_left(deadline_t d)
{
    /* Cycles still left before the deadline expires: 0 once it has. What a
     * caller needs when the deadline is not just a check but a countdown to
     * arm something with -- ipc.c's waiting calls arm the core's one-shot
     * timer with it as their timeout alarm. */
    uint32_t gone = __picorv32_rdcycle() - d.start;
    return (gone >= d.cycles) ? 0u : d.cycles - gone;
}

/**
 * @brief Halt the core until an interrupt line is pending or a deadline passes.
 *
 * The core sleeps (`WFI`) instead of polling. It wakes when any interrupt
 * line is pending, whether or not that line is unmasked, or when the
 * deadline runs out, so the caller re-checks its own condition afterwards and
 * calls again if it still has time left. Returns at once if the deadline has
 * already passed.
 *
 * The core's one-shot timer is used for the timeout and put back afterwards:
 * a countdown the program had armed is held across the sleep and re-armed
 * after it, late by at most the sleep. A program that arms its own timer tick
 * must not expect it to be served while this call sleeps.
 *
 * @param d Deadline to wake up at.
 */
void deadline_sleep(deadline_t d);

/**
 * @brief Busy-wait for a number of milliseconds.
 * @param ms Duration in milliseconds.
 */
void delay_ms(uint32_t ms);

#endif /* DELAY_H */
