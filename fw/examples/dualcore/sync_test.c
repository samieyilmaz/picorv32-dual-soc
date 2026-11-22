/* dualcore_sync: the upper API layer (fw/sdk/hal/ipc.h, step 5) on the real
 * SoC: mutex, semaphore, queue, message pool and log ring, with both cores
 * using them at once. A test image, not an example to learn from; sim/
 * tb_dual.v (make simdual, +MODE=3) runs it and checks the same facts from
 * the outside -- above all that the mutex-protected counter reads exactly
 * 20000 in the mailbox RAM, which no broken mutex can produce.
 *
 * What it covers, in order (core 0 drives, core 1 answers; dc_go is the
 * command, dc_step the progress, both in the mailbox RAM):
 *
 *   A0. the doorbell wake, on the program's FIRST sleeping wait: core 1 holds
 *      the mutex for HOLD_MS, core 0 waits for it with a timeout far longer
 *      than that and must be woken about when core 1 unlocks, not by the
 *      timeout. (Later waits cannot tell: see ipc_sleep_until().)
 *   A. the counter. Both cores lock one mutex 10000 times each from their
 *      main loops and increment one shared counter under it. Exactly 20000
 *      is the check: the increment is a read-modify-write, so any run where
 *      both cores held the mutex at once loses updates and the total comes
 *      up short. This is the test that fails if the internal lock is
 *      skipped (the mutation check in the plan).
 *   B. the owner rules, from the wrong side: core 1 unlocks the mutex core 0
 *      holds (IPC_ERR_NOT_OWNER), tries to lock it (IPC_ERR_BUSY) and asks
 *      mutex_owner() (core 0's id); core 0, holding it, locks again
 *      (IPC_ERR_RECURSE -- not recursive), then unlocks (IPC_OK) and reads
 *      the owner of a free mutex (-1).
 *   C. sleeping on a mutex. Core 1 takes it and holds it for 4 ms; core 0's
 *      short timeout expires first (IPC_ERR_TIMEOUT), then a long one
 *      succeeds once core 1's unlock rings the reserved doorbell bit and
 *      wakes the sleep. The elapsed time proves it really waited.
 *   D. the semaphore and the queue, fed from core 1's timer interrupt: 16
 *      ticks, each one sem_post() and one queue_try_push() from the
 *      handler; core 0's main loop sem_wait()s (asleep, woken by the
 *      doorbell the post rings) and queue_pop()s the values 0..15 in order
 *      -- both wake paths, and both calls legal in a handler.
 *   E. the message pool: core 0 exhausts it (47 blocks, then NULL, then
 *      every block back), core 1 allocates three, fills and sends them --
 *      and its own msg_recv() on an empty FIFO returns NULL first. Core 0
 *      receives the three, checks their contents and frees them.
 *   F. the log ring: core 1 writes 512 known characters into it while
 *      core 0 drains concurrently; every byte arrives, in order, none
 *      dropped (the ring never overflows: 512 written into 1024). Then a
 *      short final log goes out through ipc_log_drain() to the UART.
 *
 * Core 0 reports on the LEDs: 0x600D when every check passed, 0xE0nn with
 * the number of the first one that failed otherwise. Core 1 has no
 * peripheral here, so it reports failures in dc_c1_panic for core 0 to show
 * (a write to the LED block would be refused and would itself be a fault).
 */

#include "picorv_soc.h"
#include "ipc.h"
#include "uart.h"

#define ROUNDS       10000u   /* counter increments per core */
#define TICKS        16u      /* timer interrupt posts in phase D */
#define TICK_PERIOD  5000u    /* cycles between two of them */
#define HOLD_MS      4u       /* phase C: how long core 1 holds the mutex */
#define LOG_ROWS     32u      /* phase F: rows of LOG_PATTERN through the ring */
#define MSGS         3u       /* phase E: blocks core 1 sends */

/* Waiting calls' timeouts. Anything here failing means something is broken,
 * so they are generous against a slow core 1, not tight. */
#define T_LONG   IPC_MS(200)
#define T_SHORT  IPC_MS(2)
#define T_STEP   IPC_MS(500)   /* waiting for core 1 to answer a phase */

#define LOG_PATTERN "0123456789ABCDEF"

/* ---- the objects, all in the mailbox RAM ---------------------------------- */

__SHARED_BSS mutex_t               dc_mutex;
__SHARED_BSS volatile uint32_t     dc_counter;    /* the 20000 check */
__SHARED_BSS semaphore_t           dc_sem;
__SHARED_BSS queue_t               dc_queue;
__SHARED_BSS uint32_t              dc_qslots[8];  /* 1-word items, depth 8 */

/* The phase handshake: core 0 writes dc_go, core 1 answers with dc_step.
 * Both monotonic, both single-writer, so no lock -- the "one writer, one
 * reader" row of the design document's table. */
__SHARED_BSS volatile uint32_t     dc_go;
__SHARED_BSS volatile uint32_t     dc_step;

/* Phase results, core 1 -> core 0. */
__SHARED_BSS volatile uint32_t     dc_c1_panic;      /* a core 1 check that failed */
__SHARED_BSS volatile uint32_t     dc_c1_locks;      /* its own successful locks */
__SHARED_BSS volatile int32_t      dc_c1_unlock_err; /* phase B: unlocking core 0's mutex */
__SHARED_BSS volatile int32_t      dc_c1_try_err;    /* phase B: locking while core 0 holds it */
__SHARED_BSS volatile int32_t      dc_c1_own;        /* phase B: mutex_owner from core 1 */
__SHARED_BSS volatile uint32_t     dc_c1_holding;    /* phase C: core 1 now holds the mutex */
__SHARED_BSS volatile uint32_t     dc_ticks;         /* phase D: items its IRQ pushed */
__SHARED_BSS volatile uint32_t     dc_irq_lost;      /* phase D: post/push failures (0) */
__SHARED_BSS volatile uint32_t     dc_c1_msg_ok;     /* phase E: all three blocks taken */
__SHARED_BSS volatile uint32_t     dc_c1_msg_null;   /* phase E: msg_recv() on an empty FIFO */
__SHARED_BSS volatile uint32_t     dc_log_done;      /* phase F: core 1 finished logging */


/* Core 1's own, not shared: the timer interrupt's item values. Core 0 has
 * its own copy of the variable and never touches it. */
static uint32_t dc_tick;

static void fail(unsigned n)
{
    GPIO->OUT = 0xE000u | n;
    for (;;)
        __asm__ volatile ("");
}

static void show(uint32_t v)
{
    GPIO->OUT = v;
}

static void park(void)
{
    for (;;)
        __asm__ volatile ("");
}

/* A check that failed: core 0 shows it on the LEDs at once, core 1 reports
 * it for core 0 to show (the LED block is not core 1's peripheral here, so
 * core 1 writing it would be a refused access on top of the bug). */
static void bail(unsigned n)
{
    if (core_id() == 0)
        fail(n);
    dc_c1_panic = n;
    ipc_barrier();
    park();
}

/* Core 1's failures reach core 0 through dc_c1_panic; the step waits check
 * it, so the failing phase is the one that gets reported. */
static void wait_for_step(uint32_t s)
{
    deadline_t d = deadline_start(T_STEP);
    while (dc_step < s) {
        if (dc_c1_panic)
            fail(200u + dc_c1_panic);
        if (deadline_expired(d))
            fail(100u + s);
    }
}

static void wait_for_flag(volatile uint32_t *f, uint32_t v, unsigned n)
{
    deadline_t d = deadline_start(T_STEP);
    while (*f != v)
        if (deadline_expired(d))
            fail(n);
}

/* ---- phase A: the counter, both cores, under one mutex -------------------- */

static void counter_loop(void)
{
    unsigned ok = 0;
    for (unsigned i = 0; i < ROUNDS; i++) {
        if (mutex_lock(&dc_mutex, T_LONG) != IPC_OK)
            bail(40);
        dc_counter++;
        ok++;
        if (mutex_unlock(&dc_mutex) != IPC_OK)
            bail(41);
    }
    if (core_id() == 1) {
        dc_c1_locks = ok;                 /* core 0's count shows up as fail(4) */
        ipc_barrier();
    }
}

/* ---- phase D: the timer interrupt feeds the semaphore and the queue ------- */

/* The handler is __RAMFUNC like any latency-sensitive handler, and calls
 * only things that never sleep (sem_post, queue_try_push). It is bound in
 * core 0's vector table too, but core 0 never unmasks Timer_IRQn, so it
 * only ever runs on core 1. */
__RAMFUNC void Timer_IRQHandler(void)
{
    uint32_t v = dc_tick++;
    int ok = sem_post(&dc_sem) == IPC_OK &&
             queue_try_push(&dc_queue, &v) == IPC_OK;
    if (ok) {
        dc_ticks++;
        if (dc_ticks < TICKS)
            Timer_Config(TICK_PERIOD);    /* one-shot: re-arm for the next */
        else
            IRQ_DisableIRQ(Timer_IRQn);
    } else {
        dc_irq_lost++;                    /* a post or a push was dropped */
    }
}

/* ---- phase E: the message pool, from core 1's side ------------------------ */

static void msg_phase(void)
{
    msg_t *m[MSGS];
    dc_c1_msg_ok = 1;
    for (unsigned k = 0; k < MSGS; k++) {
        m[k] = msg_alloc();
        if (!m[k]) {
            dc_c1_msg_ok = 0;
            break;
        }
        m[k]->id  = 0xA000u + k;
        m[k]->len = k + 1;
        for (uint32_t j = 0; j < m[k]->len; j++)
            m[k]->data[j] = 0xC0DE0000u + (k << 8) + j;
    }
    for (unsigned k = 0; k < MSGS; k++)
        if (m[k] && msg_send(m[k]) != IPC_OK)
            dc_c1_msg_ok = 0;

    /* Core 1's own RX FIFO is empty (its sends went to core 0's), so this
     * is the empty-FIFO NULL, not a race. */
    dc_c1_msg_null = (msg_recv() == 0);
    ipc_barrier();
}

/* ---- phases F/G: the log ring, core 1 producing --------------------------- */

static void log_phase(void)
{
    for (unsigned r = 0; r < LOG_ROWS; r++) {
        const char *p = LOG_PATTERN;
        while (*p)
            ipc_log(*p++);
    }
    ipc_barrier();
    dc_log_done = 1;
}

/* ---- core 1 --------------------------------------------------------------- */

/* Runs on core 1. Each phase is commanded once through dc_go and answered
 * once with dc_step; core 1 clears dc_go BEFORE publishing dc_step, so the
 * command is consumed exactly once (running it again on the next pass
 * through the switch would repeat the phase -- and in phase D re-arm the
 * timer forever) and a command core 0 writes after seeing dc_step cannot
 * be erased by the clear (it happens after it, in core 1's program order). */
static void core1_main(void)
{
    for (;;) {
        switch (dc_go) {
        case 1:                                /* A: the counter */
            counter_loop();
            dc_go = 0;
            ipc_barrier();
            dc_step = 1;
            break;
        case 2:                                /* B: from the wrong side */
            dc_c1_unlock_err = mutex_unlock(&dc_mutex);
            dc_c1_try_err    = mutex_try_lock(&dc_mutex);
            dc_c1_own        = mutex_owner(&dc_mutex);
            dc_go = 0;
            ipc_barrier();
            dc_step = 2;
            break;
        case 3: {                              /* C: hold the mutex a while */
            if (mutex_lock(&dc_mutex, T_LONG) != IPC_OK)
                bail(42);
            dc_c1_holding = 1;
            ipc_barrier();
            deadline_t d = deadline_start(HOLD_MS);
            while (!deadline_expired(d))
                ;
            mutex_unlock(&dc_mutex);
            dc_go = 0;
            ipc_barrier();
            dc_step = 3;
            break;
        }
        case 4:                                /* D: arm the timer; IRQs do the rest */
            dc_tick   = 0;
            dc_ticks  = 0;
            dc_irq_lost = 0;
            IPC->FIFO_IE = 0;                  /* nothing listens to the FIFO here */
            IPC->DB_IE   = 0;                  /* ... or the doorbell, on core 1 */
            IRQ_EnableIRQ(Timer_IRQn);
            Timer_Config(TICK_PERIOD);
            dc_go = 0;
            ipc_barrier();
            dc_step = 4;
            break;
        case 5:                                /* E: three blocks through the pool */
            msg_phase();
            dc_go = 0;
            ipc_barrier();
            dc_step = 5;
            break;
        case 6:                                /* F: fill the ring */
            log_phase();
            dc_go = 0;
            ipc_barrier();
            dc_step = 6;
            break;
        case 7:                                /* G: the drain's own bytes */
            ipc_log('D');
            ipc_log('R');
            ipc_log('A');
            ipc_log('I');
            ipc_log('N');
            ipc_log('\n');
            dc_go = 0;
            ipc_barrier();
            dc_step = 7;
            break;
        default:
            __asm__ volatile ("");             /* idle until the next command */
            break;
        }
    }
}

/* ---- core 0 ----------------------------------------------------------------- */

/* Exhaust the pool and hand every block back, while core 1 is idle: 47
 * allocations, one NULL past the end, 47 frees, and the pool's own count
 * back where it started. */
static void pool_exhaust_test(void)
{
    msg_t *held[IPC_MSG_COUNT];
    unsigned n = 0;

    while (n < IPC_MSG_COUNT) {
        msg_t *m = msg_alloc();
        if (!m)
            fail(22);
        held[n++] = m;
    }
    if (msg_alloc() != 0)
        fail(23);
    for (unsigned i = 0; i < n; i++)
        if (msg_free(held[i]) != IPC_OK)
            fail(24);
    if (IPC_POOL->free_count != IPC_MSG_COUNT)
        fail(25);
}

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);
    uart_init();                              /* phase G's drain has somewhere to go */

    mutex_init(&dc_mutex);
    sem_init(&dc_sem, 0);
    queue_init(&dc_queue, dc_qslots, 8, 1);
    msg_pool_setup();
    ring_init(IPC_RING);
    dc_counter = 0;
    ipc_barrier();

    show(0x0001u);
    /* Core 1 gets no peripheral at all: the timer it sleeps on is its own,
     * and everything it talks through is the IPC block and the mailbox. */
    if (ipc_setup(0, 0, core1_main) != IPC_OK)
        fail(1);

    /* A0. the doorbell wake, on the first sleeping wait of the run. Core 1 takes
     * the mutex and holds it for HOLD_MS; core 0 waits for it with a timeout far
     * longer than that. What ends the wait is core 1's unlock ringing the
     * reserved doorbell bit, so it must end about when the mutex is released.
     * Without the wake (the doorbell line never enabled) the sleeper is left to
     * its timeout alarm and waits about T_LONG instead -- and still gets IPC_OK,
     * so only the upper bound below can tell. It has to be the FIRST sleep: once
     * an alarm has fired its pending bit stays set and every later waitirq of the
     * core returns at once (see ipc_sleep_until()), so a later wait polls and
     * would pass this check whether or not the doorbell works. */
    show(0x0002u);
    dc_go = 3;                                /* the same "hold the mutex a while" as C */
    ipc_barrier();
    wait_for_flag(&dc_c1_holding, 1, 60);
    uint32_t t_wake = __picorv32_rdcycle();
    if (mutex_lock(&dc_mutex, T_LONG) != IPC_OK)          fail(38);
    if (__picorv32_rdcycle() - t_wake > IPC_MS(HOLD_MS * 4)) fail(39);
    if (mutex_unlock(&dc_mutex) != IPC_OK)                fail(40);
    wait_for_step(3);
    dc_c1_holding = 0;                        /* back to the start for A and the real C */
    dc_step       = 0;
    ipc_barrier();

    /* A. the mutex-protected counter: 10000 + 10000, exactly. */
    show(0x0003u);
    dc_go = 1;
    ipc_barrier();
    counter_loop();                           /* core 0 counts alongside core 1 */
    wait_for_step(1);
    if (dc_counter != 2u * ROUNDS)            fail(2);
    if (dc_c1_locks != ROUNDS)                fail(3);
    if (dc_c1_panic)                          fail(200u + dc_c1_panic);

    /* B. the owner rules. */
    show(0x0007u);
    if (mutex_try_lock(&dc_mutex) != IPC_OK)          fail(5);
    if (mutex_try_lock(&dc_mutex) != IPC_ERR_RECURSE) fail(6);
    if (mutex_owner(&dc_mutex) != 0)                  fail(7);
    dc_go = 2;
    ipc_barrier();
    wait_for_step(2);
    if (dc_c1_unlock_err != IPC_ERR_NOT_OWNER)        fail(8);
    if (dc_c1_try_err != IPC_ERR_BUSY)                fail(9);
    if (dc_c1_own != 0)                               fail(10);
    if (mutex_unlock(&dc_mutex) != IPC_OK)            fail(11);
    if (mutex_owner(&dc_mutex) != -1)                 fail(12);

    /* C. sleeping on a held mutex: the timeout first, then the wake. */
    show(0x000Fu);
    dc_go = 3;
    ipc_barrier();
    wait_for_flag(&dc_c1_holding, 1, 60);
    if (mutex_lock(&dc_mutex, T_SHORT) != IPC_ERR_TIMEOUT) fail(13);
    uint32_t t0 = __picorv32_rdcycle();
    if (mutex_lock(&dc_mutex, T_LONG) != IPC_OK)          fail(14);
    if (__picorv32_rdcycle() - t0 < IPC_MS(HOLD_MS / 4))   fail(15);
    if (mutex_unlock(&dc_mutex) != IPC_OK)                fail(16);
    wait_for_step(3);

    /* D. the semaphore and the queue, both fed by core 1's timer IRQ. One
     * round at a time, so the depth-8 queue never fills. */
    show(0x001Fu);
    dc_go = 4;
    ipc_barrier();
    wait_for_step(4);
    for (unsigned i = 0; i < TICKS; i++) {
        uint32_t v;
        if (sem_wait(&dc_sem, T_LONG) != IPC_OK)       fail(17);
        if (queue_pop(&dc_queue, &v, T_LONG) != IPC_OK) fail(18);
        if (v != i) { show(0xE000u | ((i & 0xFu) << 8) | (v & 0xFFu)); park(); }
    }
    if (dc_irq_lost != 0)                              fail(20);
    if (dc_ticks != TICKS)                             fail(21);

    /* E. the message pool. */
    show(0x003Fu);
    pool_exhaust_test();
    dc_go = 5;
    ipc_barrier();
    wait_for_step(5);
    if (dc_c1_panic)                                   fail(200u + dc_c1_panic);
    if (!dc_c1_msg_ok)                                 fail(26);
    if (!dc_c1_msg_null)                               fail(27);
    for (unsigned k = 0; k < MSGS; k++) {
        msg_t *m;
        deadline_t d = deadline_start(T_STEP);
        while ((m = msg_recv()) == 0)
            if (deadline_expired(d))                   fail(28);
        if (m->id != 0xA000u + k)                      fail(29);
        if (m->len != k + 1)                           fail(30);
        for (uint32_t j = 0; j < m->len; j++)
            if (m->data[j] != 0xC0DE0000u + (k << 8) + j) fail(31);
        if (msg_free(m) != IPC_OK)                     fail(32);
    }
    if (IPC_POOL->free_count != IPC_MSG_COUNT)         fail(33);

    /* F. the log ring: core 1 writes while core 0 drains. */
    show(0x007Fu);
    dc_go = 6;
    ipc_barrier();
    unsigned total = 0;
    char c;
    for (;;) {
        while (ring_get(IPC_RING, &c)) {
            if (c != LOG_PATTERN[total & 15u])         fail(34);
            total++;
        }
        if (dc_log_done)
            break;
    }
    while (ring_get(IPC_RING, &c)) {                   /* the tail past the last look */
        if (c != LOG_PATTERN[total & 15u])             fail(35);
        total++;
    }
    if (total != LOG_ROWS * 16u)                       fail(36);

    /* G. and the drain to the UART, with a known count. */
    show(0x00FFu);
    dc_go = 7;
    ipc_barrier();
    wait_for_step(7);
    if (ipc_log_drain() != 6)                          fail(37);

    show(0x600Du);
    for (;;)
        __asm__ volatile ("");
}
