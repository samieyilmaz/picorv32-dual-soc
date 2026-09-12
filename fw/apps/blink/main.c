/* Blink: the default program. Executes in place from the flash window and
 * idles while the timer interrupt walks a bit across the LEDs. */

#include "picorv_soc.h"

/* One-shot timer re-arm value: 20 ms at 50 MHz. Overridden by the
 * simulation build: the hardware value is far too slow to simulate. */
#ifndef TICK_CYCLES
#define TICK_CYCLES 1000000u
#endif

/* Overrides the weak default. __RAMFUNC: it runs on every tick, so keep it
 * in BRAM next to the dispatcher rather than behind a cache miss. */
__RAMFUNC void Timer_IRQHandler(void)
{
    /* One-shot: re-arm every tick. */
    Timer_Config(TICK_CYCLES);

    /* Walking bit across LD0..LD15. */
    static uint32_t pattern = 1;
    GPIO->OUT = pattern;
    pattern <<= 1;
    if (pattern > 0x8000u)
        pattern = 1;
}

int main(void)
{
    IRQ_EnableIRQ(Timer_IRQn);
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    /* Arm the one-shot: the handler re-arms it every tick. */
    Timer_Config(TICK_CYCLES);

    /* Plain idle for the first cut; __WFI() is the natural idle, but the
     * empty XIP loop keeps the cache-hit assertions in the testbench
     * meaningful. */
    for (;;) {
        __asm__ volatile ("");
    }
}
