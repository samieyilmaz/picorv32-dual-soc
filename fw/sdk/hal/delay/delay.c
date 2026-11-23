/* Busy-wait timing off the cycle counter (core_picorv32.h, via
 * picorv_soc.h), shared by every driver/example that needs to hold for a
 * fixed time or poll with a timeout, with no timer IRQ set up.
 *
 * There is only one clock source on this SoC, SYS_CLK_HZ, so a free
 * function/struct is all any of this needs. ms stays well under the
 * ~85 s wrap period at 50 MHz for any delay or timeout a caller actually
 * asks for; unsigned subtraction on the wrapping counter handles that
 * wraparound correctly either way.
 */

#include "hal/delay/delay.h"
#include "picorv_soc/picorv_soc.h"

/* The alarm for the deadline's remaining cycles is the core's own one-shot
 * timer: __WFI (waitirq) wakes on nothing but a pending line, so without it
 * a sleep nobody rings would run straight past its deadline. The timer's own
 * interrupt is masked for the sleep (the alarm must not dispatch the
 * program's handler), and afterwards the timer is put back the way it was:
 * disarmed if the alarm fired, or re-armed with the countdown the caller had
 * (anything else woke us -- the program's own alarm continues, late by this
 * sleep and no more).
 *
 * One cost is accepted rather than worked around: picorv32's timer pending
 * bit is LATCHED (one of the three bits of LATCHED_IRQ) and software can
 * only clear it by TAKING an interrupt -- there is no register write for
 * it, and manufacturing one (rebinding the vector and unmasking the line
 * for a dispatch) turned out to race the waitirq completion the alarm is
 * born from. So when the alarm has fired the bit stays pending, masked,
 * and every waitirq of this core returns at once from then on: later
 * sleeps still work, still bounded by their deadlines, but they poll
 * instead of sleeping until the program next takes an interrupt of its own
 * (which clears the bit). The same pending bit means a program that unmasks
 * Timer_IRQn afterwards sees one tick of its handler that it did not arm. */
void deadline_sleep(deadline_t d)
{
    uint32_t left = deadline_left(d);
    if (!left)
        return;

    uint32_t tm = IRQ_GetEnableIRQ(Timer_IRQn);
    if (tm)
        IRQ_DisableIRQ(Timer_IRQn);      /* the alarm must not dispatch theirs */
    uint32_t prev = Timer_Config(left);  /* the alarm; prev = what was armed before */
    uint32_t pend = __WFI();             /* waitirq: returns on ANY pending line */
    if (pend & (1u << Timer_IRQn))
        Timer_Config(0);                 /* the alarm fired: off again (its pending
                                            bit stays, see above) */
    else
        Timer_Config(prev);              /* not ours: the caller's countdown continues */
    if (tm)
        IRQ_EnableIRQ(Timer_IRQn);
}

void delay_ms(uint32_t ms)
{
    deadline_t d = deadline_start(ms);

    while (!deadline_expired(d)) {
        /* busy wait */
    }
}
