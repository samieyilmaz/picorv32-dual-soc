/* Switches: hardware demo for the SWITCH/BUTTON gpio_in blocks. All 16
 * switches and three of the four buttons are edge-interrupt sources;
 * btnR is left polled (CFG = GPIOIN_EDGE_NONE) to show that path too. */

#include "picorv_soc/picorv_soc.h"
#include "hal/gpio_in/gpio_in.h"

/* State shared between main and both handlers. The core never nests
 * interrupts -- irq_active blocks dispatch of a new one until retirq
 * (rtl/vendor/picorv32.v) -- so Switch_IRQHandler and Button_IRQHandler
 * can never preempt each other or themselves. The only race left is a
 * handler preempting main between main reading this state and main
 * finishing its own write to GPIO->OUT; see refresh_leds() below. */
static volatile uint32_t invert; /* 0 or 0xFFFF, toggled by btnU/L/D */
static volatile uint32_t blank;  /* 1 while main sees btnR held      */

/* Recompute and write LD0..LD15. always_inline so every call site --
 * both handlers and main's guarded block -- performs the DATA read and
 * OUT write as one straight-line sequence, with no separate call into a
 * shared (and possibly cached-out) flash function on the latency path.
 *
 * Called from handler context, where the core is already atomic (no
 * nested IRQ), and from main with Switch_IRQn/Button_IRQn masked around
 * the call. Without that masking, a handler could run between main
 * reading blank/invert/DATA and main's store to GPIO->OUT, and main's
 * stale write would then clobber the handler's fresher one. */
static inline __attribute__((always_inline)) void refresh_leds(void)
{
    GPIO->OUT = blank ? 0u : (SWITCH->DATA ^ invert);
}

/* Overrides the weak default. __RAMFUNC: switches can toggle rapidly
 * (bounce-filtered but still per-edge), so keep the handler in BRAM
 * rather than behind a cache miss. */
__RAMFUNC void Switch_IRQHandler(void)
{
    /* Must clear the PEND bits this handler services: the line is
     * level-sensitive (|PEND) and re-enters right after retirq otherwise. */
    uint32_t pend = gpioin_pending(SWITCH);
    gpioin_clear(SWITCH, pend);

    refresh_leds();
}

__RAMFUNC void Button_IRQHandler(void)
{
    uint32_t pend = gpioin_pending(BUTTON);
    gpioin_clear(BUTTON, pend);

    /* btnU: rising only -> toggle on press.
     * btnD: falling only -> toggle on release.
     * btnL: both -> toggle on press AND release, so the invert is only
     * in effect while btnL is actually held down. */
    if (pend & BTN_U)
        invert ^= 0xFFFFu;
    if (pend & BTN_D)
        invert ^= 0xFFFFu;
    if (pend & BTN_L)
        invert ^= 0xFFFFu;

    refresh_leds();
}

int main(void)
{
    /* All 16 switches: interrupt on either edge. */
    gpioin_set_edge(SWITCH, 0xFFFFu, GPIOIN_EDGE_BOTH);

    /* btnR is left at its reset CFG (GPIOIN_EDGE_NONE): main polls it
     * below instead of taking an interrupt for it. */
    gpioin_set_edge(BUTTON, BTN_U, GPIOIN_EDGE_RISING);
    gpioin_set_edge(BUTTON, BTN_D, GPIOIN_EDGE_FALLING);
    gpioin_set_edge(BUTTON, BTN_L, GPIOIN_EDGE_BOTH);

    /* Drop edges recorded between the CFG writes above and here -- e.g. the
     * first debounce sample after reset seeing a switch that was already
     * on. Nothing is lost: refresh_leds() below reads DATA directly. */
    gpioin_clear(SWITCH, 0xFFFFu);
    gpioin_clear(BUTTON, BTN_U | BTN_L | BTN_R | BTN_D);

    refresh_leds();

    IRQ_EnableIRQ(Switch_IRQn);
    IRQ_EnableIRQ(Button_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    /* btnR has no IRQ: poll DATA and only touch the LEDs -- and only
     * take the IRQ-masked section below -- when its state actually
     * changes, so a held-and-steady btnR costs nothing per loop. */
    uint32_t btnr_was = 0;
    for (;;) {
        uint32_t btnr_now = gpioin_read(BUTTON) & BTN_R;
        if (btnr_now != btnr_was) {
            btnr_was = btnr_now;

            /* See refresh_leds(): mask both lines for the whole
             * read-decide-write sequence so a handler cannot land in the
             * middle of it and have its update overwritten by this
             * stale one. */
            IRQ_DisableIRQ(Switch_IRQn);
            IRQ_DisableIRQ(Button_IRQn);
            blank = (btnr_now != 0);
            refresh_leds();
            IRQ_EnableIRQ(Switch_IRQn);
            IRQ_EnableIRQ(Button_IRQn);
        }
    }
}
