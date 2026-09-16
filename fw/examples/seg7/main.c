/* Seven-segment counter: executes in place from the flash window and lets
 * the timer interrupt drive a 0..9999 decimal counter on the 4-digit
 * display. The demo point is what is NOT here: no refresh loop, no scan
 * timer of our own -- one seg7_dec() store per tick is the whole display
 * update, because the multiplexing lives in rtl/seg7.v.
 */

#include "picorv_soc.h"
#include "seg7.h"

/* One-shot timer re-arm value: 100 ms at 50 MHz -- 10 counts/s, human
 * readable, a full 0..9999 sweep in under 17 minutes. Overridden by the
 * simulation build: the hardware value is far too slow to simulate. */
#ifndef TICK_CYCLES
#define TICK_CYCLES 5000000u
#endif

/* Overrides the weak default. __RAMFUNC: it runs on every tick, so keep it
 * in BRAM next to the dispatcher rather than behind a cache miss. */
__RAMFUNC void Timer_IRQHandler(void)
{
    /* One-shot: re-arm every tick. */
    Timer_Config(TICK_CYCLES);

    static uint32_t count = 0;
    seg7_dec(count, SEG7_DP(1));    /* DP after digit 1: 1234 reads as 12.34 */
    count++;
    if (count > 9999u)
        count = 0;
}

int main(void)
{
    IRQ_EnableIRQ(Timer_IRQn);
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    /* Arm the one-shot: the handler re-arms it every tick. */
    Timer_Config(TICK_CYCLES);

    for (;;) {
        __asm__ volatile ("");
    }
}
