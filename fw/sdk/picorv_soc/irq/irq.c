/* Interrupt vector table, default handlers and dispatcher for the PicoRV32
 * SoC -- the C half of the startup code (startup.S holds the
 * assembly entry stub).
 *
 * PicoRV32 has a single hardware vector (PROGADDR_IRQ): on an interrupt the
 * core jumps to one fixed address, so the per-source dispatch a hardware
 * interrupt controller would otherwise do is done here in software, through
 * a table of handler pointers.
 *
 * Handlers are bound by name: every table entry names a weak
 * <Name>_IRQHandler aliased to a default, and a program overrides one just
 * by defining a function of that name. IRQ_SetVector() rebinds at runtime.
 * The aliases must live in this file: an alias has to name a symbol defined
 * in the same translation unit.
 *
 * The table is shadowed: linked at VMA 0 (BRAM -- writable, and a dispatch
 * never touches the flash path) with its LMA at the first words of the
 * flash image; Reset_Handler copies it before interrupts are unmasked.
 * Reset is deliberately NOT an entry: PROGADDR_RESET is a hardware
 * parameter, not a fetched word, so a word-0 stack pointer / word-1 reset
 * entry would be decorative.
 */

#include "picorv_soc/picorv_soc.h"

/* Register save area for _irq_stub (startup.S). The 1 KB IRQ
 * stack itself is linker-provided: _irq_stack_top in picorv_soc.ld. */
uint32_t irq_save[17];

uint32_t __irq_active;

/* Observable by tests. */
volatile uint32_t irq_unhandled_count;

/* ---- default handlers ------------------------------------------------------ */

/* Private output for Fault_Handler: the device layer must not depend on
 * drivers/, and a fault report has to work in every program. Plain, NOT
 * __RAMFUNC: helper code may stay XIP in flash; only the entry/dispatch
 * path must be BRAM. Readable only once the program has set UART->DIV. */
static void fault_putc(char c)
{
    if (c == '\n')
        UART->DATA = '\r';
    UART->DATA = (uint32_t)(uint8_t)c;
}

static void fault_puts(const char *s)
{
    while (*s)
        fault_putc(*s++);
}

/* 8 hex digits, shifts only -- no '/' or '%', and no __udivsi3 reference.
 * This build is rv32im now, but a fault handler is the wrong place to lean
 * on hardware div's variable latency, so it stays shift-based regardless. */
static void fault_puthex(uint32_t v)
{
    static const char hex[] = "0123456789abcdef";
    for (int i = 28; i >= 0; i -= 4)
        fault_putc(hex[(v >> i) & 0xf]);
}

/* Decimal, values < 100 only (irq numbers), repeated subtraction instead
 * of division. */
static void fault_putdec(unsigned v)
{
    unsigned tens = 0;
    while (v >= 10u) {
        v -= 10u;
        tens++;
    }
    if (tens)
        fault_putc((char)('0' + tens));
    fault_putc((char)('0' + v));
}

__RAMFUNC void Default_Handler(void)
{
    irq_unhandled_count++;
}

/* q0 for a fault is reg_next_pc (rtl/vendor/picorv32.v:1325), already
 * advanced past the offending instruction: the address reported below is
 * the one AFTER the fault, and a handler that returned would skip the
 * instruction rather than loop on it. This handler must not itself fault:
 * a fault while irq_active falls through to cpu_state_trap and halts the
 * core (rtl/vendor/picorv32.v:1608). */
__RAMFUNC void Fault_Handler(void)
{
    fault_puts("\n*** fault: irq ");
    fault_putdec((unsigned)IRQ_GetActive());
    fault_puts(", pc after fault 0x");
    fault_puthex(__picorv32_getq0());
    fault_puts("\n");

    /* BusFault_IRQn carries extra, decodable information the other fault
     * lines don't: which address it was and what kind of access it was.
     * BUSFAULT->PEND is read-only here (this handler never returns, so
     * there is no need to clear it -- see the loop below), and the block
     * itself is always ready with no read side effects, so this cannot
     * itself fault. */
    if (IRQ_GetActive() == BusFault_IRQn) {
        uint32_t info = BUSFAULT->INFO;
        uint32_t pend = BUSFAULT->PEND;

        fault_puts("    busfault addr 0x");
        fault_puthex(BUSFAULT->ADDR);
        fault_puts(", ");
        fault_puts((info & BUSFAULT_INFO_INSTR) ? "instruction fetch" :
                    (info & BUSFAULT_INFO_WRITE) ? "write" : "read");
        if (pend & BUSFAULT_PEND_OVFL)
            fault_puts(" (+ more faults dropped, overflow)");
        fault_puts("\n");
    }

    for (;;)
        ;
}

/* The three lines Fault_Handler is bound to by default, unmasked in one
 * mask change instead of three: every program wants all of them. */
void IRQ_EnableFaults(void)
{
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old & ~((1u << Ebreak_IRQn) | (1u << BusError_IRQn) |
                               (1u << BusFault_IRQn)));
}

/* ---- weak bindings ----------------------------------------------------------- */

#define WEAK_ALIAS(fn) __attribute__((weak, alias(#fn)))

void Timer_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void Ebreak_IRQHandler(void)   WEAK_ALIAS(Fault_Handler);
void BusError_IRQHandler(void) WEAK_ALIAS(Fault_Handler);
void Switch_IRQHandler(void)   WEAK_ALIAS(Default_Handler);
void Button_IRQHandler(void)   WEAK_ALIAS(Default_Handler);
/* Fault_Handler, not Default_Handler: a stray pointer landing on no
 * decoded peripheral is exactly the kind of bug Default_Handler's silent
 * count-and-return would hide. It should be loud. */
void BusFault_IRQHandler(void) WEAK_ALIAS(Fault_Handler);
void IRQ6_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ7_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ8_IRQHandler(void)     WEAK_ALIAS(Default_Handler);
void IRQ9_IRQHandler(void)     WEAK_ALIAS(Default_Handler);
void IRQ10_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ11_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ12_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ13_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ14_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ15_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ16_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ17_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ18_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ19_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ20_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ21_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ22_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ23_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ24_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ25_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ26_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ27_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ28_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ29_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ30_IRQHandler(void)    WEAK_ALIAS(Default_Handler);
void IRQ31_IRQHandler(void)    WEAK_ALIAS(Default_Handler);

/* ---- vector table ------------------------------------------------------------ */

/* Non-const: it lives in BRAM and IRQ_SetVector() writes it. Volatile for
 * the same reason as the extern declaration in core_picorv32.h: it is read
 * here on every interrupt and rewritten at run time, so the compiler may
 * neither cache an entry across a rebind nor drop a rebind it thinks no one
 * reads. KEEP()ed by the linker script, which also asserts it is exactly 32
 * words at the BRAM base (0x20000000 -- everything below 0x08000000, address
 * 0 included, is the unmapped NULL guard band). */
volatile IRQHandler_t __VECTOR_TABLE[32] __attribute__((section(".isr_vector"), used)) = {
    Timer_IRQHandler,       /*  0  built-in timer               */
    Ebreak_IRQHandler,      /*  1  EBREAK / illegal instruction */
    BusError_IRQHandler,    /*  2  misaligned / bus error       */
    Switch_IRQHandler,      /*  3  SWITCH gpio: |IRQ_PEND        */
    Button_IRQHandler,      /*  4  BUTTON gpio: |IRQ_PEND        */
    BusFault_IRQHandler,     /*  5  BUSFAULT recorder: |PEND     */
    IRQ6_IRQHandler,         /*  6..31  cpu_irq[31:6], tied off  */
    IRQ7_IRQHandler,
    IRQ8_IRQHandler,
    IRQ9_IRQHandler,
    IRQ10_IRQHandler,
    IRQ11_IRQHandler,
    IRQ12_IRQHandler,
    IRQ13_IRQHandler,
    IRQ14_IRQHandler,
    IRQ15_IRQHandler,
    IRQ16_IRQHandler,
    IRQ17_IRQHandler,
    IRQ18_IRQHandler,
    IRQ19_IRQHandler,
    IRQ20_IRQHandler,
    IRQ21_IRQHandler,
    IRQ22_IRQHandler,
    IRQ23_IRQHandler,
    IRQ24_IRQHandler,
    IRQ25_IRQHandler,
    IRQ26_IRQHandler,
    IRQ27_IRQHandler,
    IRQ28_IRQHandler,
    IRQ29_IRQHandler,
    IRQ30_IRQHandler,
    IRQ31_IRQHandler,
};

/* ---- dispatcher -------------------------------------------------------------- */

/* Called by _irq_stub with q1. q1 carries EVERY pending bit, and the core
 * has already cleared all of them on entry (eoi <= irq_pending & ~irq_mask,
 * rtl/vendor/picorv32.v:1511-1513); servicing only the lowest set bit
 * would silently drop the others -- level sources would re-assert, a
 * pulse source would not -- so walk the whole mask before returning. */
__RAMFUNC void irq_dispatch(uint32_t pending)
{
    for (uint32_t i = 0; pending; i++, pending >>= 1)
        if (pending & 1u) {
            __irq_active = i;
            __VECTOR_TABLE[i]();
        }
}
