/* Switches: hardware demo for the SWITCH/BUTTON GPIO blocks. All 16
 * switches and three of the four buttons are edge-interrupt sources;
 * btnR is left polled (GPIO_EDGE_NONE) to show that path too. */

#include "picorv_soc/picorv_soc.h"
#include "hal/gpio/gpio.h"

/* State shared between main and both handlers. The core never nests
 * interrupts -- irq_active blocks dispatch of a new one until retirq
 * (rtl/vendor/picorv32.v) -- so Switch_IRQHandler and Button_IRQHandler
 * can never preempt each other or themselves. The only race left is a
 * handler preempting main between main reading this state and main
 * finishing its own write to the LEDs; see refresh_leds() below. */
static volatile uint32_t invert; /* 0 or 0xFFFF, toggled by btnU/L/D */
static volatile uint32_t blank;  /* 1 while main sees btnR held      */

/* Recompute and write LD0..LD15. always_inline so every call site --
 * both handlers and main's guarded block -- performs the IN read and
 * LED write as one straight-line sequence, with no separate call into a
 * shared (and possibly cached-out) flash function on the latency path.
 *
 * Called from handler context, where the core is already atomic (no
 * nested IRQ), and from main with Switch_IRQn/Button_IRQn masked around
 * the call. Without that masking, a handler could run between main
 * reading blank/invert/IN and main's store to the LEDs, and main's
 * stale write would then clobber the handler's fresher one. */
static inline __attribute__((always_inline)) void refresh_leds(void)
{
    gpio_port_write(LED, blank ? 0u : (gpio_port_read(SWITCH) ^ invert));
}

/* Overrides the weak default. __RAMFUNC: switches can toggle rapidly
 * (bounce-filtered but still per-edge), so keep the handler in BRAM
 * rather than behind a cache miss. */
__RAMFUNC void Switch_IRQHandler(void)
{
    /* Must clear the PEND bits this handler services: the line is
     * level-sensitive (|PEND) and re-enters right after retirq otherwise. */
    uint32_t pend = gpio_port_irq_pending(SWITCH);
    gpio_port_irq_clear(SWITCH, pend);

    refresh_leds();
}

__RAMFUNC void Button_IRQHandler(void)
{
    uint32_t pend = gpio_port_irq_pending(BUTTON);
    gpio_port_irq_clear(BUTTON, pend);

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
    gpio_port_irq_config(SWITCH, 0xFFFFu, GPIO_EDGE_BOTH);

    /* btnR is left at its reset setting (GPIO_EDGE_NONE): main polls it
     * below instead of taking an interrupt for it. */
    gpio_port_irq_config(BUTTON, BTN_U, GPIO_EDGE_RISING);
    gpio_port_irq_config(BUTTON, BTN_D, GPIO_EDGE_FALLING);
    gpio_port_irq_config(BUTTON, BTN_L, GPIO_EDGE_BOTH);

    /* Drop edges recorded between the configuration above and here -- e.g. the
     * first debounce sample after reset seeing a switch that was already
     * on. Nothing is lost: refresh_leds() below reads IN directly. */
    gpio_port_irq_clear(SWITCH, 0xFFFFu);
    gpio_port_irq_clear(BUTTON, BTN_U | BTN_L | BTN_R | BTN_D);

    refresh_leds();

    IRQ_EnableIRQ(Switch_IRQn);
    IRQ_EnableIRQ(Button_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    /* btnR has no IRQ: poll IN and only touch the LEDs -- and only
     * take the IRQ-masked section below -- when its state actually
     * changes, so a held-and-steady btnR costs nothing per loop. */
    uint32_t btnr_was = 0;
    for (;;) {
        uint32_t btnr_now = gpio_port_read(BUTTON) & BTN_R;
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
