/* dualcore: the first two-core program. Core 0 starts core 1; core 1 writes a
 * pattern into the mailbox RAM and sends core 0 a FIFO word; core 0 checks
 * both, plus everything that makes the two cores' memories behave the way
 * docs/dual-core-design.md says they do:
 *
 *   - core 1 has its OWN copy of every ordinary global: dc_private has the same
 *     address on both cores, core 0 sets it to one value, core 1 to another, and
 *     neither sees the other's. core 1's copy also starts from the image's
 *     initial value, freshly (the core1_entry start-up copies .data into core
 *     1's BRAM), including after a restart;
 *   - .shared (initialised) and .shared_bss (zero) are the mailbox RAM, set up
 *     by core 0's Reset_Handler alone: core 1 sees the initial value core 0
 *     copied from flash, and the changes core 0 made before releasing it. Its
 *     start-up neither re-copies .shared nor re-zeroes .shared_bss, so a
 *     restart does not reset them either;
 *   - the pattern core 1 wrote into a __SHARED_BSS word and the FIFO word it
 *     sent both arrive, in that order (the word is the "published" signal, and
 *     ipc_barrier() sits between the two stores).
 *
 * It runs the whole sequence twice, the second time restarting core 1 while
 * it is parked in its idle loop (core1_start() stops it first), to show that a
 * restart gives core 1 fresh private data and leaves the shared data alone.
 * The first round starts core 1 with ipc_setup(), which also hands it one
 * peripheral (the display GPIO block JA_GPIO) and locks the ownership table;
 * the restart is core1_start(), which leaves the table alone.
 *
 * What core 1 does with the peripherals is checked as well: it writes JA_GPIO
 * (its own) and reads back what it wrote, and it reads and writes the LED
 * register, which is core 0's: the read must return 0 although the LEDs show
 * a value, the write must change nothing, and core 1's own BUSFAULT must
 * hold the first of the two refused accesses (the read) and the overflow flag
 * for the second.
 *
 * The result is on the LEDs: 0x600D when every check passed, 0xE0nn with the
 * number of the first check that failed otherwise. sim/tb_dual.v (make
 * simdual) runs this image on the real SoC and checks the same facts from the
 * outside, in the RAMs themselves. The comparison constants below are repeated
 * there: a change here needs the same change in the testbench.
 *
 * Both cores also sum the first 64 words of the boot ROM (core 0 before the
 * release, core 1 in core1_main, core 0 again and again while it waits for the
 * FIFO word) and core 0 checks the two sums agree: the ROM has one read port
 * per core, so the reads overlap, and that is the check that both ports return
 * the same, right words while both cores are using them.
 */

#include "picorv_soc.h"
#include "ipc.h"

#define SHARED_INIT_VALUE  0x5EED1234u   /* the .shared initialiser */
#define TOUCHED_INITIAL    7u            /* .shared, changed by core 0 before the release */
#define TOUCHED_BY_CORE0   99u
#define PRE_BY_CORE0       0x1234u       /* .shared_bss, written by core 0 before the release */
#define PRIVATE_INITIAL    0x11111111u   /* .data: same initial value for both cores */
#define PRIVATE_CORE0      0xC0C0C0C0u
#define PRIVATE_CORE1      0xC1C1C1C1u
#define PATTERN            0xA5A5C3C3u
#define FIFO_WORD          0xC1F10001u
#define JA_VALUE           0x2u          /* what core 1 writes to its own JA_GPIO */

/* One per core: the same address, each core's own BRAM. */
uint32_t dc_private = PRIVATE_INITIAL;

/* In the mailbox RAM, seen by both. The .shared pair starts from the flash
 * image (copied by core 0), the rest from zero. */
__SHARED volatile uint32_t dc_shared_init    = SHARED_INIT_VALUE;
__SHARED volatile uint32_t dc_shared_touched = TOUCHED_INITIAL;

__SHARED_BSS volatile uint32_t dc_pre;            /* written by core 0 before core 1 runs */
__SHARED_BSS volatile uint32_t dc_pattern;        /* written by core 1 */
__SHARED_BSS volatile uint32_t dc_c1_core_id;     /* what core 1 saw and did, for core 0 to check */
__SHARED_BSS volatile uint32_t dc_c1_init;
__SHARED_BSS volatile uint32_t dc_c1_touched;
__SHARED_BSS volatile uint32_t dc_c1_pre;
__SHARED_BSS volatile uint32_t dc_c1_private_start;
__SHARED_BSS volatile uint32_t dc_c1_private_after;
__SHARED_BSS volatile uint32_t dc_c1_rom_sum;
__SHARED_BSS volatile uint32_t dc_c1_ja;          /* JA_GPIO, which core 1 owns: read back what it wrote */
__SHARED_BSS volatile uint32_t dc_c1_led_read;    /* the LED register, core 0's: must read 0 */
__SHARED_BSS volatile uint32_t dc_c1_bf_addr;     /* core 1's BUSFAULT after its two refused accesses */
__SHARED_BSS volatile uint32_t dc_c1_bf_info;
__SHARED_BSS volatile uint32_t dc_c1_bf_pend;

/* Core 0 gives core 1 the display GPIO block and nothing else: the LEDs,
 * the UART and the rest stay core 0's. */
static const io_owner_t owners[] = {
    { DEV_JA_GPIO, CORE1 },
};

/* Sum of the first 64 words of the boot ROM (read-only, the same on both
 * cores through their own ROM ports). */
static uint32_t rom_sum(void)
{
    uint32_t sum = 0;
    for (unsigned i = 0; i < 64; i++)
        sum += ((volatile uint32_t *)BOOTROM_BASE)[i];
    return sum;
}

/* The same sum, with a few idle cycles after some of the reads (0..3, by
 * index). Core 1 sums with this one: two cores running the very same loop at
 * the very same speed keep one fixed offset between their reads, which can be
 * "never in the same cycle"; the varying delay sweeps the offset through every
 * value, so the two ROM ports are certain to be used in the same cycle at
 * some point (sim/tb_dual.v checks that they were). */
static uint32_t rom_sum_skewed(void)
{
    uint32_t sum = 0;
    for (unsigned i = 0; i < 64; i++) {
        sum += ((volatile uint32_t *)BOOTROM_BASE)[i];
        for (volatile unsigned k = 0; k < (i & 3); k++)
            ;
    }
    return sum;
}

/* Runs on core 1. */
static void core1_main(void)
{
    dc_c1_core_id       = core_id();
    dc_c1_init          = dc_shared_init;
    dc_c1_touched       = dc_shared_touched;
    dc_c1_pre           = dc_pre;
    dc_c1_private_start = dc_private;     /* core 1's own copy, from the image */
    dc_private          = PRIVATE_CORE1;
    dc_c1_private_after = dc_private;
    dc_c1_rom_sum       = rom_sum_skewed();

    JA.gpio->OUT        = JA_VALUE;       /* its own peripheral: works */
    dc_c1_ja            = JA.gpio->OUT;
    dc_c1_led_read      = GPIO->OUT;      /* core 0's: refused, reads 0 ... */
    GPIO->OUT           = 0xFFFFu;        /* ... and the write is dropped */
    dc_c1_bf_addr       = BUSFAULT->ADDR;
    dc_c1_bf_info       = BUSFAULT->INFO;
    dc_c1_bf_pend       = BUSFAULT->PEND;

    dc_pattern = PATTERN;
    ipc_barrier();                        /* the pattern before the word that announces it */
    while (!fifo_can_send())
        ;
    fifo_send(FIFO_WORD);

    for (;;)
        __asm__ volatile ("");
}

static void show(uint32_t v)
{
    GPIO->OUT = v;
}

/* Stops at the first failed check: the LEDs then show which. */
static void fail(unsigned n)
{
    show(0xE000u | n);
    for (;;)
        ;
}

/* One round: core 0 prepares, starts core 1, waits for its FIFO word and checks
 * everything. `touched` is what core 0 puts in dc_shared_touched first. */
static void run_round(uint32_t touched, int first)
{
    dc_c1_core_id = dc_c1_init = dc_c1_touched = dc_c1_pre = 0;
    dc_c1_private_start = dc_c1_private_after = dc_c1_rom_sum = 0;
    dc_c1_ja = dc_c1_led_read = dc_c1_bf_addr = dc_c1_bf_info = dc_c1_bf_pend = 0;
    uint32_t leds = GPIO->OUT;            /* what core 1 must not be able to change */
    dc_pattern = 0;
    uint32_t rom_expected = rom_sum();

    dc_private        = PRIVATE_CORE0;
    dc_shared_touched = touched;
    dc_pre            = PRE_BY_CORE0;
    ipc_barrier();

    /* The first start also sets the ownership; a restart keeps it. */
    int r = first ? ipc_setup(owners, sizeof owners / sizeof owners[0], core1_main)
                  : core1_start(core1_main);
    if (r != IPC_OK)
        fail(1);

    /* While core 1 starts up, keep reading the boot ROM (see the header). */
    deadline_t d = deadline_start(20);
    while (!fifo_has_data()) {
        if (rom_sum() != rom_expected)
            fail(14);
        if (deadline_expired(d))
            fail(2);
    }
    if (fifo_recv() != FIFO_WORD)
        fail(3);
    ipc_barrier();                        /* the word before reading what it announces */

    if (dc_pattern != PATTERN)                     fail(4);
    if (dc_c1_core_id != 1 || core_id() != 0)      fail(5);
    if (dc_c1_init != SHARED_INIT_VALUE)           fail(6);   /* .shared copied by core 0 */
    if (dc_shared_init != SHARED_INIT_VALUE)       fail(7);
    if (dc_c1_touched != touched)                  fail(8);   /* core 1's start-up did not re-copy .shared */
    if (dc_c1_pre != PRE_BY_CORE0)                 fail(9);   /* ... nor re-zero .shared_bss */
    if (dc_c1_private_start != PRIVATE_INITIAL)    fail(10);  /* core 1's .data came fresh from the image */
    if (dc_c1_private_after != PRIVATE_CORE1)      fail(11);
    if (dc_private != PRIVATE_CORE0)               fail(12);  /* core 1 did not touch core 0's copy */
    if (fifo_has_data())                           fail(13);  /* exactly one word */
    if (dc_c1_rom_sum != rom_expected)             fail(15);  /* both ROM ports agree */
    if (dc_c1_ja != JA_VALUE)                      fail(16);  /* core 1 uses the peripheral it was given */
    if (dc_c1_led_read != 0)                       fail(17);  /* a refused read returns 0 */
    if (GPIO->OUT != leds)                         fail(18);  /* a refused write changes nothing */
    if (dc_c1_bf_addr != GPIO_BASE ||
        dc_c1_bf_info != 0)                        fail(19);  /* BUSFAULT holds the first: the read */
    if (dc_c1_bf_pend != (BUSFAULT_PEND_FAULT | BUSFAULT_PEND_OVFL))
                                                   fail(20);  /* ... and an overflow for the write */
    if (IPC->ACCESS_LOCK != 1 ||
        IPC->ACCESS[DEV_JA_GPIO] != CORE1 ||
        IPC->ACCESS[DEV_LED] != CORE0)             fail(21);  /* the table is as set, and locked */
}

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    show(0x0001u);
    run_round(TOUCHED_BY_CORE0, 1);

    show(0x0003u);
    run_round(TOUCHED_BY_CORE0 + 1, 0);          /* a restart: fresh private data, shared data kept */

    show(0x600Du);
    for (;;)
        __asm__ volatile ("");
}
