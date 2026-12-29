/* dualcore_own: peripheral ownership on the real SoC. A test image, not an
 * example to learn from; sim/soc/tb_dual.v (make simdual, +MODE=2) runs it and
 * checks the same facts from the outside (the interrupt lines, the shared
 * slaves' grants, the refusal counts).
 *
 * What it covers, in order:
 *   1. the reset state: every peripheral is core 0's, and core 0 can use the
 *      LED block's OUT_SET / OUT_CLR / OUT_XOR aliases;
 *   2. interrupt routing: with the switch and button interrupts pending (the
 *      testbench raises one pin of each), core 0 steps IRQ_ROUTE through all
 *      16 values and shows each on the LEDs (0x7000 | value); the testbench
 *      checks, per value, which core's IRQ 3 and IRQ 4 lines are high. No
 *      interrupt is enabled on either core, so nothing is taken;
 *   3. ipc_setup() with the LEDs SHARED, JA_GPIO core 1's, the switch
 *      interrupt to both cores and the button interrupt to nobody (shown as
 *      0x7100 for the testbench), then the lock: core 0's later writes to
 *      ACCESS, IRQ_ROUTE and ACCESS_LOCK change nothing and raise no fault;
 *   4. core 0 using JA_GPIO, which it no longer owns: the read returns 0, the
 *      write is dropped, and its own BUSFAULT holds the read;
 *   5. core 1, with its own shared accesses: it uses JA_GPIO and the LEDs; its
 *      reads and writes of core 0's UART and 7-segment display, and its
 *      writes to ACCESS, IRQ_ROUTE and ACCESS_LOCK, are refused (the reads
 *      return 0, nothing changes, its BUSFAULT holds the first one);
 *   6. both cores change different LED bits at once, 1001 XORs each (an odd
 *      count, so a single lost update flips the result), and core 0 checks
 *      the sum: the aliases lose nothing when the two cores' writes meet.
 *
 * Core 0 reports on the LEDs: 0x600D when every check passed, 0xE0nn with the
 * number of the first one that failed otherwise.
 */

#include "picorv_soc/picorv_soc.h"
#include "led_report.h"
#include "hal/ipc/ipc.h"
#include "hal/delay/delay.h"

#define XOR_ROUNDS  1001u
#define UART_DIV    0x55u

__SHARED_BSS volatile uint32_t own_step;       /* core 1 -> core 0: how far core 1 got */
__SHARED_BSS volatile uint32_t own_go;         /* core 0 -> core 1: what core 1 may do next */
__SHARED_BSS volatile uint32_t own_c1_ja;
__SHARED_BSS volatile uint32_t own_c1_ja_after;
__SHARED_BSS volatile uint32_t own_c1_uart;
__SHARED_BSS volatile uint32_t own_c1_acc0;
__SHARED_BSS volatile uint32_t own_c1_route;
__SHARED_BSS volatile uint32_t own_c1_lock;
__SHARED_BSS volatile uint32_t own_c1_bf_addr;
__SHARED_BSS volatile uint32_t own_c1_bf_info;
__SHARED_BSS volatile uint32_t own_c1_bf_pend;
__SHARED_BSS volatile uint32_t own_c1_done;

/* The two cores' XOR loops run from BRAM, so they are tight and the two
 * stores meet at the LED block's arbiter again and again. Core 1 adds idle
 * cycles that vary with the index (`skew` 7; core 0 uses 0): two identical
 * loops keep one fixed offset and might never meet, and a delay that is
 * always a multiple of some number of cycles only reaches some offsets, so
 * the delay has a 12-cycle part (0..3 times) and a 4-cycle one (every other
 * four iterations). Together they sweep the offset through every value, so
 * the two stores do land in the same cycle (the testbench counts that they
 * did). */
__RAMFUNC static void xor_loop(uint32_t mask, unsigned skew)
{
    for (uint32_t i = 0; i < XOR_ROUNDS; i++) {
        LED->OUT_XOR = mask;
        for (volatile unsigned k = 0; k < (i & skew & 3u); k++)
            ;
        if (i & skew & 4u)
            __asm__ volatile ("nop");
    }
}

/* Core 1's side of the last test: wait for core 0's go flag in a loop that
 * runs from BRAM, so that core 1 starts the moment core 0 does -- from flash,
 * a cache miss would let core 0 finish its whole loop first. */
__RAMFUNC static void xor_loop_when_go(uint32_t mask, unsigned skew)
{
    while (own_go != 3)
        ;
    xor_loop(mask, skew);
}

static void wait_for(volatile uint32_t *p, uint32_t v)
{
    deadline_t d = deadline_start(20);
    while (*p != v) {
        if (deadline_expired(d))
            for (;;)
                ;                     /* the LEDs stay: the testbench times out */
    }
}

/* Runs on core 1. */
static void core1_main(void)
{
    JA.gpio->OUT      = 2;            /* its own: works */
    own_c1_ja         = JA.gpio->OUT;
    own_step          = 1;
    wait_for(&own_go, 1);

    own_c1_ja_after   = JA.gpio->OUT; /* core 0's write to it was dropped */

    own_c1_uart       = UART->DIV;    /* core 0's: refused, reads 0 */
    SEG7->DATA        = 0x1234;       /* ... dropped (any value: the register is raw) */
    IPC->ACCESS[DEV_UART] = SHARED;   /* core 0 only: refused */
    IPC->IRQ_ROUTE    = 0;
    IPC->ACCESS_LOCK  = 0;
    own_c1_acc0       = IPC->ACCESS[DEV_UART];   /* reads are allowed: unchanged */
    own_c1_route      = IPC->IRQ_ROUTE;
    own_c1_lock       = IPC->ACCESS_LOCK;
    own_c1_bf_addr    = BUSFAULT->ADDR;          /* the UART read was the first */
    own_c1_bf_info    = BUSFAULT->INFO;
    own_c1_bf_pend    = BUSFAULT->PEND;
    own_step          = 2;
    wait_for(&own_go, 2);

    LED->OUT_SET     = 0xF000;       /* the LEDs are SHARED */
    own_step          = 3;
    xor_loop_when_go(0x0100, 7);
    own_c1_done       = 1;

    for (;;)
        __asm__ volatile ("");
}

static void spin(unsigned n)
{
    for (volatile unsigned i = 0; i < n; i++)
        ;
}

int main(void)
{
    /* No interrupt is enabled: the routing is observed on the lines. */
    UART->DIV = UART_DIV;

    /* 1. reset state, and the aliases */
    show(0x00F0);
    LED->OUT_SET = 0x000F;
    if (LED->OUT != 0x00FF)                       fail(1);
    LED->OUT_CLR = 0x0033;
    if (LED->OUT != 0x00CC)                       fail(2);
    LED->OUT_XOR = 0x00FF;
    if (LED->OUT != 0x0033)                       fail(3);
    JA.gpio->OUT_SET = 0x3;
    JA.gpio->OUT_CLR = 0x1;
    if (JA.gpio->OUT != 0x2)                       fail(4);
    JA.gpio->OUT = 0;
    for (unsigned d = 0; d <= DEV_SPICFG; d++)
        if (IPC->ACCESS[d] != CORE0)               fail(5);
    if (IPC->IRQ_ROUTE != 0x5)                     fail(6);

    /* 2. interrupt routing: one rising edge on pin 0 of each input, then
     * every route value in turn */
    SWITCH->IRQ_RISE = 1;                          /* pin 0, rising */
    BUTTON->IRQ_RISE = 1;
    show(0x7F00);                                  /* the testbench raises sw[0] and btn[0] */
    /* In the simulation the pins go up at once; on the board a person does it --
     * switch 0 up, btnU pressed -- so the wait is long. The loop ends the moment
     * both edges are seen, so the length costs the simulation nothing. */
    deadline_t d = deadline_start(60000);
    while ((SWITCH->IRQ_PEND & 1) == 0 || (BUTTON->IRQ_PEND & 1) == 0)
        if (deadline_expired(d))                   fail(7);
    for (uint32_t r = 0; r < 16; r++) {
        IPC->IRQ_ROUTE = r;
        if (IPC->IRQ_ROUTE != r)                   fail(8);
        show(0x7000u | r);
        spin(300);                                 /* the testbench looks in here */
    }

    /* 3. ipc_setup() and the lock */
    static const io_owner_t owners[] = {
        { DEV_LED, SHARED }, { DEV_JA_GPIO, CORE1 },
        { DEV_IRQ_SWITCH, SHARED }, { DEV_IRQ_BUTTON, NO_CORE },
    };
    static const io_owner_t bad_dev[]   = { { 12, CORE1 } };   /* one past DEV_IRQ_BUTTON */
    static const io_owner_t bad_owner[] = { { DEV_LED, 4 } };
    if (ipc_setup(bad_dev, 1, core1_main) != IPC_ERR_ARG)     fail(9);
    if (ipc_setup(bad_owner, 1, core1_main) != IPC_ERR_ARG)   fail(10);
    if (IPC->ACCESS_LOCK != 0 || IPC->CORE1_RUN != 0)         fail(11);   /* a bad table writes nothing */
    if (ipc_setup(owners, 4, core1_main) != IPC_OK)           fail(12);
    if (ipc_setup(owners, 4, core1_main) != IPC_ERR_LOCKED)   fail(13);
    show(0x7100);                                  /* switch IRQ to both cores, button IRQ to none */

    if (IPC->ACCESS_LOCK != 1)                     fail(14);
    if (IPC->ACCESS[DEV_LED] != SHARED || IPC->ACCESS[DEV_JA_GPIO] != CORE1 ||
        IPC->ACCESS[DEV_UART] != CORE0 || IPC->ACCESS[DEV_SPICFG] != CORE0)
                                                   fail(15);
    if (IPC->IRQ_ROUTE != 0x3)                     fail(16);
    IPC->ACCESS[DEV_UART] = SHARED;                /* frozen: ignored, no fault */
    IPC->ACCESS[DEV_JA_GPIO] = CORE0;
    IPC->IRQ_ROUTE = 0xF;
    IPC->ACCESS_LOCK = 0;
    if (IPC->ACCESS[DEV_UART] != CORE0 || IPC->ACCESS[DEV_JA_GPIO] != CORE1 ||
        IPC->IRQ_ROUTE != 0x3 || IPC->ACCESS_LOCK != 1)
                                                   fail(17);
    if (BUSFAULT->PEND != 0)                       fail(18);   /* freezing is not a bus error */

    /* 4. core 0 uses core 1's peripheral */
    wait_for(&own_step, 1);
    if (own_c1_ja != 2)                            fail(19);   /* core 1 used its own */
    if (JA.gpio->OUT != 0)                         fail(20);   /* refused read: 0, not 2 */
    JA.gpio->OUT = 1;                              /* refused write */
    if (BUSFAULT->PEND != (BUSFAULT_PEND_FAULT | BUSFAULT_PEND_OVFL) ||
        BUSFAULT->ADDR != JA_GPIO_BASE || BUSFAULT->INFO != 0)
                                                   fail(21);   /* the read, then an overflow */
    BUSFAULT->PEND = 0x3;

    /* 5. core 1's refused accesses */
    own_go = 1;
    wait_for(&own_step, 2);
    if (own_c1_ja_after != 2)                      fail(22);   /* core 0's write never reached it */
    if (own_c1_uart != 0)                          fail(23);
    if (UART->DIV != UART_DIV)                     fail(24);   /* core 0 still reads its own */
    if (SEG7->DATA != 0)                           fail(25);   /* core 1's write was dropped */
    if (own_c1_acc0 != CORE0 || own_c1_route != 0x3 || own_c1_lock != 1)
                                                   fail(26);
    if (own_c1_bf_addr != UART_BASE || own_c1_bf_info != 0 ||
        own_c1_bf_pend != (BUSFAULT_PEND_FAULT | BUSFAULT_PEND_OVFL))
                                                   fail(27);

    /* 6. both cores on the LEDs at once */
    show(0x0000);
    LED->OUT_SET = 0x00F0;
    own_go = 2;
    wait_for(&own_step, 3);                        /* core 1 has set its high bits and spins */
    own_go = 3;
    xor_loop(0x0001, 0);
    wait_for(&own_c1_done, 1);
    if (LED->OUT != 0xF1F1)                       fail(28);

    show(0x600D);
    for (;;)
        __asm__ volatile ("");
}
