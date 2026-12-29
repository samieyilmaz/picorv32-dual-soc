/* Driver for the inter-core block (rtl/soc/ipc.v, IPC in picorv_soc.h): both
 * layers of the dual-core API (docs/dual-core-design.md, "User API"). The
 * lower one, first below, is thin wrappers over the registers, for code that
 * wants deterministic timing and no overhead; the upper one, further down,
 * is mutex/semaphore/queue/message-pool/log-ring built on it. The one piece
 * of assembly it needs (core1_entry, and the shared word it reads) is in
 * fw/sdk/picorv32/startup.S.
 *
 * What the hardware gives (rtl/soc/ipc.v): 16 hardware locks (a read acquires,
 * a write releases -- the one atomic operation a CPU without atomic
 * instructions has), two 32-word FIFOs (one per direction, IRQ 6 when yours
 * is not empty), a doorbell (IRQ 7), and core 1's run control. Every access
 * is one bus transaction served alone by the block's arbiter, so a single
 * register read or write is atomic; a read-modify-write (x++) is not.
 *
 * What is shared and what is not: every global variable exists once PER CORE
 * (the same address is each core's own BRAM); only data placed in the mailbox
 * RAM with __SHARED / __SHARED_BSS (core_picorv32.h) is visible to both.
 * Shared variables are volatile, and ipc_barrier() goes between writing data
 * and publishing it (a flag, a FIFO word): the cores are in order and nothing
 * shared is cached, so the hardware keeps each core's stores in program order,
 * but the COMPILER does not.
 *
 * Starting core 1 is core 0's job, from main(), and so is deciding who may
 * use which peripheral: after reset every peripheral belongs to core 0 only,
 * and ipc_setup() hands some to core 1 (or to both) before it starts it. A
 * core that touches a peripheral it does not own gets what an unmapped
 * address gives (a read returns 0, a write changes nothing) and its own
 * BUSFAULT records the access (rtl/soc/soc.v, "Peripheral ownership"). Once
 * ipc_setup() has run the table is locked until reset. Without ipc_setup()
 * core 1 never runs.
 *
 * ipc_setup() points CORE1_ENTRY at core1_entry (the app image's own core 1
 * start-up: its own sp/gp, its own copy of the IRQ header and .data, its own
 * zeroed .bss, never .shared/.shared_bss), stores core1_main in ipc_core1_fn,
 * one word in the mailbox RAM that core1_entry reads, releases core 1 and
 * waits for the boot-ROM stub's `started` with a timeout. core1_main never
 * returns (if it does, core 1 parks). Core 1 runs the SAME image as core 0:
 * the code is shared (in flash, each core through its own cache), the data
 * is not.
 *
 * Restarting core 1 later (to run something else, or the same thing afresh)
 * is core1_start(): it stops core 1 if it runs and starts it again with the
 * ownership as locked, which ipc_setup() cannot do a second time. It is the
 * one thing that still needs core1_start() as a function of its own, and
 * ipc_setup() shares its start-up code.
 */

#include "hal/ipc/ipc.h"
#include "hal/delay/delay.h"
#include "hal/uart/uart.h"  /* ipc_log_drain() writes the log ring out through it */

/* How long core1_start() waits for core 1's stub to report `started` (it
 * does so within a few dozen cycles of the release, from the boot ROM, with
 * no flash access), and how long core1_stop() waits for core 1 to finish a
 * peripheral access it was in the middle of. */
#ifndef IPC_START_TIMEOUT_MS
#define IPC_START_TIMEOUT_MS 10u
#endif
#ifndef IPC_STOP_TIMEOUT_MS
#define IPC_STOP_TIMEOUT_MS  100u
#endif

/* ---- hardware locks ------------------------------------------------------ */

/* "Claiming" is acquiring: there is no registry in the hardware, the read
 * that returned 1 IS the reservation, and the lock stays held by this core
 * until it releases it. Another core calling this at the same time is
 * served by the same arbiter in turn, so two claimers never get the same
 * lock -- but the same program claiming twice without releasing will simply
 * burn locks. */
int lock_claim_unused(void)
{
    for (unsigned n = 4; n < 16; n++)
        if (lock_try(n))
            return (int)n;
    return IPC_ERR_BUSY;
}

/* ---- core 1 control (core 0 only) --------------------------------------------- */

/* core1_entry is the app image's core 1 start-up (startup.S);
 * ipc_core1_fn is the one mailbox word it calls through. Both are defined
 * there; the second is not meant to be touched by anything but this file. */
extern void core1_entry(void);
extern void (*volatile ipc_core1_fn)(void);

/* The stop takes effect once core 1 has no peripheral access in flight (a
 * UART/SPI/I2C data write waiting for its byte is let finish, and core 1
 * starts no new one meanwhile -- rtl/soc/ipc.v, "Stopping core 1"), which this
 * waits for, up to IPC_STOP_TIMEOUT_MS. Stopping core 1 also releases its
 * locks and empties its RX FIFO and doorbell bits; anything it left in the
 * mailbox RAM stays -- including the UPPER layer's objects: a mutex_t core 1
 * held stays held=1/owner=1 forever (mutex_unlock refuses core 0, and a
 * restarted core 1 does not re-init it), so a stop-then-restart program
 * needs its own convention for re-initialising shared objects in that
 * window if the stopped core might have held one. */
int core1_stop(void)
{
    if (core_id() != 0)
        return IPC_ERR_NOT_CORE0;

    IPC->CORE1_RUN = 0;
    deadline_t d = deadline_start(IPC_STOP_TIMEOUT_MS);
    while (IPC->CORE1_RUN & IPC_RUN_STOPPING) {
        if (deadline_expired(d))
            return IPC_ERR_TIMEOUT;
    }
    return IPC_OK;
}

/* Release core 1 on fn and wait for it to report `started`. The part
 * ipc_setup() and core1_start() share; core 0 only (the callers check). */
static int ipc_core1_launch(void (*fn)(void))
{
    if (IPC->CORE1_RUN & (IPC_RUN | IPC_RUN_STOPPING)) {
        int r = core1_stop();
        if (r != IPC_OK)
            return r;
    }

    /* Everything core 1 will read is in place before the release. */
    ipc_core1_fn = fn;
    IPC->CORE1_ENTRY = (uint32_t)(uintptr_t)core1_entry;
    ipc_barrier();
    IPC->CORE1_RUN = IPC_RUN;

    deadline_t d = deadline_start(IPC_START_TIMEOUT_MS);
    while (!(IPC->C1_STATUS & IPC_C1_STARTED)) {
        if (deadline_expired(d)) {
            IPC->CORE1_RUN = 0;
            return IPC_ERR_TIMEOUT;
        }
    }
    return IPC_OK;
}

/* Core 1's table is applied in full before the lock is set (ACCESS and
 * IRQ_ROUTE are frozen by it until reset) and the lock before core 1 is
 * released, so core 1 never runs with a table that can still change. The
 * table is validated completely before anything is written, so IPC_ERR_ARG
 * leaves the hardware untouched. The ownership is locked even if core 1
 * then fails to start. */
int ipc_setup(const io_owner_t *owners, unsigned n, void (*fn)(void))
{
    if (core_id() != 0)
        return IPC_ERR_NOT_CORE0;
    if (IPC->ACCESS_LOCK & 1u)
        return IPC_ERR_LOCKED;

    uint32_t access[10];
    uint32_t route = 0x5u;                   /* switch and button: core 0 */
    for (unsigned d = 0; d < 10; d++)
        access[d] = CORE0;

    for (unsigned i = 0; i < n; i++) {
        unsigned dev = owners[i].dev;
        uint32_t own = owners[i].owner;
        if (own > SHARED)
            return IPC_ERR_ARG;
        if (dev <= DEV_SPICFG)
            access[dev] = own;
        else if (dev == DEV_IRQ_SWITCH)
            route = (route & ~0x3u) | own;
        else if (dev == DEV_IRQ_BUTTON)
            route = (route & ~0xCu) | (own << 2);
        else
            return IPC_ERR_ARG;
    }

    for (unsigned d = 0; d < 10; d++)
        IPC->ACCESS[d] = access[d];
    IPC->IRQ_ROUTE = route;
    ipc_barrier();
    IPC->ACCESS_LOCK = 1u;

    return ipc_core1_launch(fn);
}

/* Does not touch the ownership table, so it is how core 1 is restarted
 * after ipc_setup(), and how a program that gives core 1 no peripheral at
 * all starts it. */
int core1_start(void (*fn)(void))
{
    if (core_id() != 0)
        return IPC_ERR_NOT_CORE0;
    return ipc_core1_launch(fn);
}

/* ========================================================================== */
/*                                                                            */
/*   THE UPPER LAYER                                                          */
/*                                                                            */
/* mutex_t, semaphore_t, queue_t, a message pool and a log ring, built on     */
/* the lower layer above. Read "Synchronisation" in docs/dual-core-design.md   */
/* first: the hardware guarantees an aligned 32-bit read or write to shared   */
/* memory is atomic (one bus transaction, served alone by the slave's         */
/* arbiter) and that a core's stores become visible in program order; it      */
/* does NOT guarantee read-modify-write, and the compiler may reorder.        */
/* Everything below is built from those two facts.                            */
/*                                                                            */
/* ---- where the numbers come from ----------------------------------------- */
/*                                                                            */
/* A CPU with no atomic instructions needs one indivisible operation to       */
/* build anything: here that is a LOCK[n] read, which tests and sets in the   */
/* one bus transaction the block's arbiter gives it. Four of the sixteen      */
/* locks are reserved for this layer so a user's own raw locks (from          */
/* lock_claim_unused(), LOCK[4] up) can never collide with it, and one        */
/* doorbell bit is reserved as the wake-up of every call below that sleeps:   */
/* a lock answers "may I touch this now?", the doorbell answers "something    */
/* happened, look", and the sleeping calls need both -- the reserved lock     */
/* makes their bookkeeping atomic, the reserved bit makes a waiter's sleep    */
/* end. The user's space starts at LOCK[4] and doorbell bit 1.                */
/*                                                                            */
/* ---- how a call sleeps, and what wakes it -------------------------------- */
/*                                                                            */
/* While a call below holds its reserved lock it masks its own core's         */
/* interrupts (ipc_sdk_mask() around the hold). That is what makes the        */
/* layer usable on a core that takes interrupts: an interrupt handler can     */
/* never run on a core that is mid-bookkeeping, so it can never wait for a    */
/* reserved lock the code it interrupted is holding -- the only deadlock the  */
/* layer could otherwise produce against itself. picorv32 blocks nested       */
/* interrupts for as long as a handler runs, whatever the mask says, so the   */
/* same two lines are harmless inside a handler.                             */
/*                                                                            */
/* The waiting calls never hold a reserved lock while they wait: they try     */
/* (a short, reserved-lock-protected attempt), and if that reports busy       */
/* they sleep and re-check. The sleep is __WFI() -- picorv32's waitirq        */
/* instruction, which returns as soon as ANY interrupt line of this core is   */
/* pending, taken or not, masked or not -- bracketed by two doorbell         */
/* operations: DB_IE bit 0 is set so the reserved bit can raise the core's    */
/* IRQ 7 line, and on every wake the pending bit is cleared again, because    */
/* the line is a level, not a pulse. So a sleeper wakes on                    */
/*                                                                            */
/*   - the other core ringing IPC_EV_SYNC, which every successful unlock,     */
/*     post and push below does after it has released the reserved lock       */
/*     (db_ring() always reaches the OTHER core's pending bits), or           */
/*   - any interrupt of its own core, taken or merely pending -- which is     */
/*     what makes the same-core cases work: an interrupt handler on the       */
/*     sleeper's own core cannot be sleeping, so a producer that is an        */
/*     interrupt handler (a timer IRQ posting a semaphore its own main loop   */
/*     waits on) needs no doorbell at all; the interrupt it already is wakes  */
/*     the waitirq,                                                           */
/*   - and, because a waitirq that nothing pends would sleep straight past    */
/*     its own deadline, the core's one-shot timer, which a sleeping call      */
/*     re-arms with the cycles its deadline has left and treats as the        */
/*     timeout alarm (ipc_sleep_until() below). That makes the timer the      */
/*     SDK's for the duration of a waiting call: the countdown a program      */
/*     armed before the call is held across it and re-armed after (late by    */
/*     the sleep, never lost), and a program that arms its own tick must      */
/*     not expect that tick to be served while a waiting call sleeps.         */
/*                                                                            */
/* The doorbell bit is deliberately lossy: it says "look again", not "one     */
/* item is waiting" (two rings before a wake are one pending bit). The        */
/* state that is actually consumed -- the mutex's held flag, the             */
/* semaphore's count, the queue's head/tail -- lives in shared memory, and   */
/* every wake re-checks it under the reserved lock. A ring that arrives       */
/* between a failed check and the sleep is not lost either: DB_PEND bit 0    */
/* is already set, so the waitirq returns at once. What CAN happen is a      */
/* spurious wake (some other line, or a ring for another waiter), which is   */
/* why the loop is check - sleep - check.                                    */
/*                                                                            */
/* With two waiters on different cores one of them can eat the count and     */
/* send the other back to sleep: the wake-up is a broadcast, not a           */
/* hand-off, and there is no queue of waiters to be fair to.                */
/*                                                                            */
/* ---- interrupt handlers -------------------------------------------------- */
/*                                                                            */
/* Only the calls that never sleep are legal inside a handler: sem_post,     */
/* mutex_try_lock, queue_try_push/try_pop, msg_alloc/send/recv/free,          */
/* ring_put, ipc_log. They can SPIN for a reserved lock for a bounded time    */
/* (IPC_SDK_LOCK_SPIN below) -- the other core holds one only for a few       */
/* instructions with its own interrupts masked, so in a correct system the   */
/* spin is a handful of cycles; if it is ever exhausted the call reports     */
/* IPC_ERR_BUSY instead of hanging. mutex_lock, sem_wait and the waiting     */
/* queue calls are NOT legal in a handler: a handler cannot sleep.           */
/*                                                                            */
/* ========================================================================== */

/* How long a call spins for a reserved lock before giving up with
 * IPC_ERR_BUSY. The holder keeps the lock for a handful of instructions and
 * masks its own interrupts while it does, so in a correct system this never
 * expires; the budget is what turns a wedged other core, a stop that caught
 * it mid-bookkeeping, or a bug in this layer into a reported error instead
 * of a hung core (and, inside a handler, into a post that was not
 * delivered). Comfortably more than one byte at 9600 baud, the slowest
 * thing a stop handshake can wait behind. */
#ifndef IPC_SDK_LOCK_SPIN
#define IPC_SDK_LOCK_SPIN 20000u
#endif

/* ---- the reserved-lock discipline ----------------------------------------- */

/* Mask this core's interrupts for the duration of a reserved-lock hold and
 * restore them after: the two lines sandwich every hold below. On a core
 * that takes no interrupts both are near-free; in a handler they are
 * effectively no-ops (picorv32 blocks nested interrupts while a handler
 * runs, so the restore cannot re-enable anything there). Pending lines stay
 * pending through the hold -- the mask gates dispatch, not the lines -- so
 * nothing an interrupt wanted to do is lost, it just waits out a hold of a
 * few cycles. */
static uint32_t ipc_sdk_mask(void)
{
    return __picorv32_maskirq(0xFFFFFFFFu);
}

static void ipc_sdk_restore(uint32_t old)
{
    __picorv32_maskirq(old);
}

/* Take reserved lock n, spinning (interrupts already masked by the caller)
 * at most IPC_SDK_LOCK_SPIN cycles. The caller releases it with
 * lock_release(); it is a plain hardware lock, so a release by a core that
 * does not hold it would be refused by the hardware rather than corrupt
 * anything -- another reason the acquire must succeed before any state is
 * touched. */
static int ipc_sdk_lock(unsigned n)
{
    deadline_t d = deadline_start_cycles(IPC_SDK_LOCK_SPIN);
    while (!lock_try(n)) {
        if (deadline_expired(d))
            return IPC_ERR_BUSY;
    }
    return IPC_OK;
}

/* ---- the timeout alarm ----------------------------------------------------- */

/* The waiting calls have deadlines, but waitirq wakes on nothing but a
 * pending line -- it would happily sleep straight past a deadline that
 * nobody rings. So a sleeping call re-arms the core's own one-shot timer
 * with the cycles the deadline has left and makes that its third wake
 * source: when the timer runs out, its pending bit rises, waitirq returns,
 * and the deadline check finally runs. That makes the timer the SDK's
 * while any waiting call sleeps, which is the one rule this layer adds:
 *
 *   a program that uses the waiting calls does not arm the timer across
 *   them. The countdown it had armed before is held across the sleep and
 *   re-armed after it (late by at most the sleep, never lost), and a
 *   program that arms its own tick must not expect that tick to be served
 *   while a waiting call sleeps.
 *
 * The alarm itself, and the cost it carries (the timer's latched pending
 * bit), are explained where it is implemented: deadline_sleep() in
 * hal/delay/delay.c. A program that unmasks Timer_IRQn after a wait has
 * sleeps sees one tick of its handler that it did not arm -- the rule above
 * is what keeps that from mattering. */

/* One bounded sleep for the waiting calls: deadline_sleep() (delay.c) does
 * the alarm and the WFI; this adds the doorbell around it. The wake line is
 * a level, not a pulse, so it is dropped again afterwards. */
static void ipc_sleep_until(deadline_t d)
{
    if (!deadline_left(d))
        return;
    /* The doorbell can only wake this core if its own mask lets the reserved
     * bit through: DB_IE is per core and 0 after reset, and IRQ 7 is
     * |(DB_PEND & DB_IE), so without this line the other core's ring never
     * reaches waitirq and every sleep lasts until its timeout alarm (the
     * waits still return the right answer, only a whole timeout late -- which
     * is why nothing but a test with an upper bound on the wait can see it).
     * Idempotent, and the read-modify-write cannot race the other core: it
     * writes only ITS OWN DB_IE. */
    IPC->DB_IE |= IPC_EV_SYNC;
    deadline_sleep(d);
    IPC->DB_PEND = IPC_EV_SYNC;          /* the wake line is a level: drop it */
}

/* ---- mutex ------------------------------------------------------------------ */

/* A non-recursive lock for "two writers" data (a counter, a list -- see the
 * "which tool for which case" table in the design document). The mutex
 * state itself is two words in shared memory, guarded by IPC_LOCK_MUTEX;
 * the mutexes you may have are limited by shared memory, not by the 16
 * hardware locks. Objects live where the caller puts them, normally
 * __SHARED_BSS, and one core initialises each before both use it (normally
 * core 0, before it starts core 1). */
void mutex_init(mutex_t *m)
{
    m->held = 0;
    m->owner = 0;
    m->contended = 0;
    ipc_barrier();
}

/* IPC_ERR_RECURSE if THIS core holds it -- the mutex is not recursive, and
 * the hardware lock underneath would make a recursive acquire deadlock
 * against itself, so it is an error rather than a spin. (The hardware would
 * in fact return "held" for a second read of the same lock by its owner; the
 * RECURSE report is what turns that into something a program can see.)
 * IPC_ERR_BUSY can also mean the reserved lock itself could not be taken
 * within IPC_SDK_LOCK_SPIN, which in a correct system does not happen --
 * the state is then untouched either way. */
int mutex_try_lock(mutex_t *m)
{
    uint32_t me = core_id();
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_BUSY;
    if (ipc_sdk_lock(IPC_LOCK_MUTEX) == IPC_OK) {
        if (m->held) {
            if (m->owner == me)
                r = IPC_ERR_RECURSE;
            else {
                m->contended++;         /* a diagnostic, not a count of waits */
                r = IPC_ERR_BUSY;
            }
        } else {
            m->held  = 1;
            m->owner = me;
            r = IPC_OK;
        }
        lock_release(IPC_LOCK_MUTEX);
    }
    ipc_sdk_restore(im);
    return r;
}

/* IPC_TIMEOUT_TRY (0) is one attempt and no sleeping. RECURSE is never
 * worth waiting out. The wake is the other core's unlock ringing
 * IPC_EV_SYNC, or any interrupt of this core; see ipc_sleep_until(). */
int mutex_lock(mutex_t *m, uint32_t timeout)
{
    deadline_t d = deadline_start_cycles(timeout);
    for (;;) {
        int r = mutex_try_lock(m);
        if (r != IPC_ERR_BUSY)
            return r;
        if (deadline_expired(d))
            return IPC_ERR_TIMEOUT;
        ipc_sleep_until(d);
    }
}

/* Only the holder may (the owner is checked under the reserved lock, so
 * unlocking from the other core -- or a free mutex -- reports
 * IPC_ERR_NOT_OWNER and changes nothing). On success the reserved doorbell
 * bit is rung to the OTHER core, because that is where any waiter on this
 * mutex must be: a same-core waiter is impossible, since a core that holds a
 * mutex cannot wait on it (RECURSE) and its handlers do not sleep. */
int mutex_unlock(mutex_t *m)
{
    uint32_t me = core_id();
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_BUSY;
    if (ipc_sdk_lock(IPC_LOCK_MUTEX) == IPC_OK) {
        if (m->held && m->owner == me) {
            m->held  = 0;
            m->owner = 0;
            r = IPC_OK;
        } else {
            r = IPC_ERR_NOT_OWNER;
        }
        lock_release(IPC_LOCK_MUTEX);
    }
    ipc_sdk_restore(im);
    if (r == IPC_OK) {
        ipc_barrier();
        db_ring(IPC_EV_SYNC);           /* wake whoever sleeps on it, next core over */
    }
    return r;
}

/* Diagnostics for the "a lock that is never released" case -- with
 * LOCK_OWNER the hardware exposes the same for raw locks. Reads it under
 * the reserved lock, so it never reports a torn state. */
int mutex_owner(mutex_t *m)
{
    uint32_t im = ipc_sdk_mask();
    int r;
    if (ipc_sdk_lock(IPC_LOCK_MUTEX) == IPC_OK) {
        r = m->held ? (int)m->owner : -1;
        lock_release(IPC_LOCK_MUTEX);
    } else {
        r = IPC_ERR_BUSY;
    }
    ipc_sdk_restore(im);
    return r;
}

/* ---- semaphore ----------------------------------------------------------- */

/* A counting semaphore: `post` adds one, `wait` takes one away when there
 * is one to take. It is the OS-shaped combination the design document
 * describes -- a counter (the reserved lock makes the count atomic) plus a
 * wake-up (the reserved doorbell bit) -- and it is what "something happened,
 * wake up" looks like when the waiter has nothing else to poll. */
void sem_init(semaphore_t *s, uint32_t initial)
{
    s->count = initial;
    s->posts = 0;
    ipc_barrier();
}

/* Never sleeps, so it is the one waiting-shaped call that is legal in an
 * interrupt handler (it can spin for the reserved lock, bounded as
 * everywhere). A post whose IPC_ERR_BUSY report is ignored is LOST: the
 * count was not incremented and nobody is woken. */
int sem_post(semaphore_t *s)
{
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_BUSY;
    if (ipc_sdk_lock(IPC_LOCK_SEM) == IPC_OK) {
        s->count++;
        s->posts++;
        r = IPC_OK;
        lock_release(IPC_LOCK_SEM);
    }
    ipc_sdk_restore(im);
    if (r == IPC_OK) {
        ipc_barrier();
        db_ring(IPC_EV_SYNC);
    }
    return r;
}

int sem_try_wait(semaphore_t *s)
{
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_EMPTY;
    if (ipc_sdk_lock(IPC_LOCK_SEM) == IPC_OK) {
        if (s->count) {
            s->count--;
            r = IPC_OK;
        }
        lock_release(IPC_LOCK_SEM);
    } else {
        r = IPC_ERR_BUSY;
    }
    ipc_sdk_restore(im);
    return r;
}

/* As with the mutex, the sleep ends on the other core's post ringing the
 * doorbell or on any interrupt of this core (a same-core producer posting
 * from its interrupt handler wakes the waitirq itself). */
int sem_wait(semaphore_t *s, uint32_t timeout)
{
    deadline_t d = deadline_start_cycles(timeout);
    for (;;) {
        if (sem_try_wait(s) == IPC_OK)
            return IPC_OK;              /* a reserved-lock BUSY is transient: retry */
        if (deadline_expired(d))
            return IPC_ERR_TIMEOUT;
        ipc_sleep_until(d);
    }
}

/* ---- queue ----------------------------------------------------------------- */

/* A queue of fixed-size items at a fixed depth, in storage the caller
 * provides (also __SHARED_BSS): the SDK holds no allocation, so the item
 * size and depth are the application's, not this file's. Items are copied
 * by value (item_words 32-bit words, word-aligned), so a queue item is a
 * plain value and not a pointer into someone's stack. `depth` must be a
 * power of two (the index wraps with a mask, so no divide is needed inside
 * the reserved-lock hold). Both counters are written by both sides in the
 * general case -- a core's main loop AND its interrupt handler may push --
 * so, unlike the log ring below, every operation takes IPC_LOCK_QUEUE; the
 * head/tail pair is still structured as "the popper advances head, the
 * pusher advances tail", which is what the SPSC ring below does without
 * any lock at all when there is exactly one of each. */
void queue_init(queue_t *q, void *slots, uint32_t depth, uint32_t item_words)
{
    q->head = 0;
    q->tail = 0;
    q->lost = 0;
    q->depth = depth;
    q->idx_mask = depth - 1u;
    q->item_words = item_words;
    q->slots = (uint32_t *)slots;
    ipc_barrier();
}

/* The data lands BEFORE the counter that publishes it, so a popper that sees
 * the new tail sees the new item too. A full queue counts the drop in
 * `lost`. */
int queue_try_push(queue_t *q, const void *item)
{
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_FULL;
    if (ipc_sdk_lock(IPC_LOCK_QUEUE) == IPC_OK) {
        if ((uint32_t)(q->tail - q->head) < q->depth) {
            uint32_t *dst = q->slots + (q->tail & q->idx_mask) * q->item_words;
            const uint32_t *src = (const uint32_t *)item;
            for (uint32_t i = 0; i < q->item_words; i++)
                dst[i] = src[i];
            ipc_barrier();
            q->tail++;
            r = IPC_OK;
        } else {
            q->lost++;
        }
        lock_release(IPC_LOCK_QUEUE);
    } else {
        r = IPC_ERR_BUSY;
    }
    ipc_sdk_restore(im);
    if (r == IPC_OK) {
        ipc_barrier();
        db_ring(IPC_EV_SYNC);   /* wake a popper sleeping on the other core */
    }
    return r;
}

int queue_try_pop(queue_t *q, void *item)
{
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_EMPTY;
    if (ipc_sdk_lock(IPC_LOCK_QUEUE) == IPC_OK) {
        if ((uint32_t)(q->tail - q->head) != 0) {
            const uint32_t *src = q->slots + (q->head & q->idx_mask) * q->item_words;
            uint32_t *dst = (uint32_t *)item;
            for (uint32_t i = 0; i < q->item_words; i++)
                dst[i] = src[i];
            /* Publish only after the copy: without this barrier the
             * compiler may sink the slot reads past the q->head++ that
             * frees the slot, racing a pusher (same or other core) that
             * has already seen head advance and is overwriting the slot
             * we are still reading -- the mirror of the barrier
             * queue_try_push has before its q->tail++. */
            ipc_barrier();
            q->head++;
            r = IPC_OK;
        }
        lock_release(IPC_LOCK_QUEUE);
    } else {
        r = IPC_ERR_BUSY;
    }
    ipc_sdk_restore(im);
    if (r == IPC_OK) {
        ipc_barrier();
        db_ring(IPC_EV_SYNC);   /* a free slot is news to a pusher on the other core */
    }
    return r;
}

int queue_push(queue_t *q, const void *item, uint32_t timeout)
{
    deadline_t d = deadline_start_cycles(timeout);
    for (;;) {
        if (queue_try_push(q, item) == IPC_OK)
            return IPC_OK;              /* a reserved-lock BUSY is transient: retry */
        if (deadline_expired(d))
            return IPC_ERR_TIMEOUT;
        ipc_sleep_until(d);
    }
}

int queue_pop(queue_t *q, void *item, uint32_t timeout)
{
    deadline_t d = deadline_start_cycles(timeout);
    for (;;) {
        if (queue_try_pop(q, item) == IPC_OK)
            return IPC_OK;              /* a reserved-lock BUSY is transient: retry */
        if (deadline_expired(d))
            return IPC_ERR_TIMEOUT;
        ipc_sleep_until(d);
    }
}

/* ---- the SDK's half of the mailbox RAM -------------------------------------- */
/*                                                                            */
/* The mailbox RAM is 8 KB (MBOX_BASE). Its LOWER 4 KB is the application's:  */
/* the .shared/.shared_bss sections the linker places there (picorv_soc.ld    */
/* asserts they stay below this line). The UPPER 4 KB is this file's, at      */
/* fixed addresses (IPC_SDK_MBOX in ipc.h) so both cores agree without        */
/* sharing a pointer:                                                         */
/*                                                                            */
/*   +0x000  ipc_pool_t   the message pool's free list (8 B used)            */
/*   +0x010  ipc_ring_t   the log ring: head, tail, then 1 KB of buffer       */
/*   +0x440  msg_t[47]    the pool's blocks, 64 B each, to the end of RAM     */
/*                                                                            */
/* Everything there is set up by the *_setup/ring_init calls below, called    */
/* by core 0 before it starts core 1 (the RAM is a block RAM that a reset     */
/* does not clear, so without that the second run would start on the first   */
/* run's leftovers). The pool's blocks are the SDK's; a program that wants    */
/* the space and not the pool simply never calls msg_pool_setup() -- but      */
/* then it must also leave the region alone, for a program linked later      */
/* may use it.                                                                */
/*                                                                            */
/* ipc.h pins this layout with _Static_asserts: with no such assert the       */
/* header once shipped a ring at +0x000 whose buffer's last 8 bytes aliased   */
/* the pool at +0x400, so a busy log corrupted the free list.                 */

/* ---- message pool --------------------------------------------------------- */

/* Handing over a buffer that is too big for a queue item: a pool of fixed
 * blocks in the mailbox RAM. A block belongs to exactly ONE core at a
 * time -- the sender gives it up at msg_send(), the receiver owns it until
 * msg_free() -- so its contents need no lock; only the free list does, and
 * that is IPC_LOCK_MSG's job. The free list is the blocks themselves: a
 * free block's first word is the index of the next free one, so no separate
 * array is spent on it. Allocation does not wait: an empty pool returns
 * NULL, and a caller that wants to wait for a block polls (or posts itself
 * a semaphore when it frees). */

/* Every block free, chained through themselves. Called once, from core 0,
 * before core 1 runs (and again only if no block can be in flight -- it
 * makes every block free, so a restart with a message still travelling
 * would free a block the sender thinks it gave away). */
void msg_pool_setup(void)
{
    for (uint32_t i = 0; i < IPC_MSG_COUNT - 1u; i++)
        *(volatile uint32_t *)&IPC_MSG_BLOCKS[i] = i + 1u;
    *(volatile uint32_t *)&IPC_MSG_BLOCKS[IPC_MSG_COUNT - 1u] = IPC_MSG_NONE;
    IPC_POOL->free_head   = 0;
    IPC_POOL->free_count  = IPC_MSG_COUNT;
    ipc_barrier();
}

/* Legal in an interrupt handler. A reserved lock that could not be had
 * returns NULL like an empty pool, which in a correct system does not
 * happen: retry. */
msg_t *msg_alloc(void)
{
    uint32_t im = ipc_sdk_mask();
    msg_t *m = 0;
    if (ipc_sdk_lock(IPC_LOCK_MSG) == IPC_OK) {
        uint32_t h = IPC_POOL->free_head;
        if (h != IPC_MSG_NONE && h < IPC_MSG_COUNT) {
            m = &IPC_MSG_BLOCKS[h];
            IPC_POOL->free_head = *(volatile uint32_t *)m;  /* the block's link word */
            IPC_POOL->free_count--;
        }
        lock_release(IPC_LOCK_MSG);
    }
    ipc_sdk_restore(im);
    return m;
}

/* The block's index goes down the FIFO as one word, tagged with
 * IPC_MSG_MARK so a receiver can tell it from any other word a program puts
 * on the same FIFO (a program that mixes the two must leave the top byte
 * 0xC1 to the pool, and decode raw words itself with msg_from_word()). The
 * contents are written BEFORE the barrier, and the barrier before the FIFO
 * word, so a receiver that gets the word gets the contents. IPC_ERR_BUSY if
 * the other core's RX FIFO is full: nothing was sent, the block is still the
 * sender's, and the sender retries (or keeps the block). */
int msg_send(msg_t *m)
{
    uint32_t i = msg_index(m);
    if (i >= IPC_MSG_COUNT)
        return IPC_ERR_ARG;             /* not one of the pool's blocks */
    ipc_barrier();
    /* The can-send check and the push are two bus transactions, so an
     * interrupt handler on THIS core running its own msg_send could slip
     * between them and steal the last free FIFO word -- the outer push
     * would then land on a full FIFO and be dropped by hardware with no
     * error back here, leaking the block. Mask, like every other
     * check-then-act in the upper layer. */
    uint32_t im = ipc_sdk_mask();
    if (!fifo_can_send()) {
        ipc_sdk_restore(im);
        return IPC_ERR_BUSY;
    }
    fifo_send(IPC_MSG_MARK | i);
    ipc_sdk_restore(im);
    return IPC_OK;
}

/* Never a wait, so it is legal in an interrupt handler, and it is why a
 * receiver can drain its FIFO in a loop until NULL. */
msg_t *msg_recv(void)
{
    if (!fifo_has_data())
        return 0;
    return msg_from_word(fifo_recv());
}

int msg_free(msg_t *m)
{
    uint32_t i = msg_index(m);
    if (i >= IPC_MSG_COUNT)
        return IPC_ERR_ARG;
    uint32_t im = ipc_sdk_mask();
    int r = IPC_ERR_BUSY;
    if (ipc_sdk_lock(IPC_LOCK_MSG) == IPC_OK) {
        *(volatile uint32_t *)m = IPC_POOL->free_head;
        ipc_barrier();
        IPC_POOL->free_head  = i;
        IPC_POOL->free_count++;
        r = IPC_OK;
        lock_release(IPC_LOCK_MSG);
    }
    ipc_sdk_restore(im);
    return r;
}

/* ---- log ring ------------------------------------------------------------- */

/* Core 1 has no UART (it is core 0's peripheral), so its console is a
 * single-producer/single-consumer ring in the mailbox RAM that core 0
 * drains to the UART -- the same idea as an OpenAMP/RPMsg virtual UART, at
 * the size of one ring. Unlike everything above it takes NO lock: exactly
 * one core puts and exactly one core gets, the producer alone advances
 * head and the consumer alone advances tail, and each counter is published
 * with a barrier after the data it announces. That is the "one writer, one
 * reader" row of the design document's table, in its purest form -- and
 * the reason it is a separate structure from queue_t, whose two-writer
 * cases need the reserved lock.
 *
 * head/tail are free-running slot counts (the index wraps with the mask,
 * the difference is the occupancy), so "full" and "empty" need no sentinel
 * and no wasted slot. A full ring DROPS the byte -- a log must never block
 * its producer, and a dropped line of a debug log is the trade for that. */

/* Core 0's half, the reason the ring exists. Returns how many bytes went out
 * this call, so a caller can drain "a bit at a time" between its own work.
 * Drains until empty: a byte time of UART per byte, so call it between other
 * work rather than in a tight loop that has something better to do. */
unsigned ipc_log_drain(void)
{
    char c;
    unsigned n = 0;
    while (ring_get(IPC_RING, &c)) {
        uart_putc(c);
        n++;
    }
    return n;
}
