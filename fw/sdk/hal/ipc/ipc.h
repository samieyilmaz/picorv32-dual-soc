/**
 * @file ipc.h
 * @brief Dual-core API: peripheral ownership, core 1 control, locks, FIFOs,
 *        doorbell, and the mutex / semaphore / queue / message / log layer.
 *
 * The API has two layers. The **lower layer** is thin access to the inter-core
 * block: hardware locks, one FIFO per direction, a doorbell and core 1's run
 * control. Every call is one bus access with deterministic timing. The
 * **upper layer** (mutex_t, semaphore_t, queue_t, the message pool and the log
 * ring) is built on it and is where most programs should start. See
 * docs/dual-core-design.md.
 *
 * @section ipc_shared Shared and private data
 * Every global variable exists once *per core*: the same address is each
 * core's own RAM. Only data placed in the mailbox RAM with `__SHARED` or
 * `__SHARED_BSS` is visible to both cores. Declare shared variables
 * `volatile`, and put ipc_barrier() between writing data and publishing it
 * (a flag, a FIFO word), and between seeing the flag and reading the data.
 * A single aligned 32-bit read or write of shared memory is atomic; a
 * read-modify-write such as `x++` is not.
 *
 * @section ipc_start Starting core 1
 * Core 0 does this from `main()`. After reset every peripheral belongs to
 * core 0 only. ipc_setup() hands some to core 1 (or to both), locks that
 * assignment until reset, and starts core 1:
 * @code
 * static const io_owner_t owners[] = {
 *     { DEV_SPI, CORE1 }, { DEV_JA_GPIO, CORE1 }, { DEV_LED, SHARED },
 * };
 * static void core1_main(void) { for (;;) { ... } }   // runs on core 1
 * if (ipc_setup(owners, 3, core1_main) != IPC_OK) { ... }
 * @endcode
 * A peripheral the table does not name stays with core 0. A core that touches
 * a peripheral it does not own reads 0, its writes change nothing, and its
 * own BUSFAULT records the access. Without ipc_setup() or core1_start(),
 * core 1 never runs. Core 1 runs the same image as core 0: the code is shared,
 * the data is not. Each core has its own stack and its own freshly
 * initialised copy of every non-shared global.
 *
 * @section ipc_reserved What the SDK reserves
 * The upper layer uses hardware locks 0..3 (#IPC_LOCK_MUTEX, #IPC_LOCK_SEM,
 * #IPC_LOCK_QUEUE, #IPC_LOCK_MSG) and doorbell bit 0 (#IPC_EV_SYNC). A program
 * that uses the upper layer must not take those locks or ring that bit. Your
 * own raw locks start at 4 (lock_claim_unused()), and your own doorbell bits
 * at 1. The upper half of the mailbox RAM (`MBOX_BASE + 0x1000`) belongs to
 * the message pool and the log ring; a program that uses neither still must
 * leave it alone.
 *
 * @section ipc_wait Waiting calls and interrupt handlers
 * Waiting calls take their timeout in clock cycles (use IPC_MS() to convert
 * milliseconds, #IPC_TIMEOUT_TRY for a single attempt) and return an `IPC_*`
 * status code. They sleep until the other core signals or the timeout
 * expires; they never hold a lock while asleep. Calls that never sleep (the
 * `*_try_*` calls, sem_post(), the `msg_*` calls, ring_put(), ipc_log()) are
 * safe inside an interrupt handler. mutex_lock(), sem_wait(), queue_push()
 * and queue_pop() are not.
 *
 * While any waiting call sleeps, the core's one-shot timer belongs to the
 * SDK. A countdown the program had armed is held across the sleep and re-armed
 * afterwards, late by at most the sleep. A program that arms its own timer
 * tick must not expect it to be served while a waiting call sleeps. The
 * timer's pending bit cannot be cleared by software once the call's own
 * timeout has fired, so afterwards later waits poll instead of sleeping until
 * the program takes an interrupt of its own.
 */

#ifndef IPC_H
#define IPC_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/** @name Status codes
 *  Returned by ipc_setup(), core1_start(), core1_stop() and every
 *  upper-layer call. @{ */
#define IPC_OK            0
#define IPC_ERR_NOT_CORE0 (-1)   /**< Only core 0 may control core 1. */
#define IPC_ERR_TIMEOUT   (-2)   /**< The timeout expired, or core 1 did not start or stop in time. */
#define IPC_ERR_ARG       (-3)   /**< ipc_setup(): unknown device or owner in the table; msg_*: not a pool block. */
#define IPC_ERR_LOCKED    (-4)   /**< ipc_setup(): the ownership is already locked (called twice). */
#define IPC_ERR_BUSY      (-5)   /**< Already held, or nowhere to put it (try_lock, msg_send, FIFO full). */
#define IPC_ERR_EMPTY     (-6)   /**< Nothing to take (sem_try_wait, queue_try_pop). */
#define IPC_ERR_FULL      (-7)   /**< No free slot (queue_try_push). */
#define IPC_ERR_RECURSE   (-8)   /**< mutex_lock()/mutex_try_lock() by the core that already holds it. */
#define IPC_ERR_NOT_OWNER (-9)   /**< mutex_unlock() by a core that does not hold it. */
/** @} */

/** Timeout value meaning one attempt and no sleeping. */
#define IPC_TIMEOUT_TRY   0u

/**
 * @brief Convert milliseconds to the clock cycles the waiting calls take.
 *
 * Timeouts beyond about 85 s are meaningless: the 32-bit cycle counter wraps.
 */
#define IPC_MS(ms)        ((ms) * (SYS_CLK_HZ / 1000u))

/* ---- peripheral ownership --------------------------------------------------- */

/**
 * @brief Device identifiers for the ownership table passed to ipc_setup().
 *
 * Values 0..9 are the index of the peripheral's access register. #DEV_SPI is
 * the Pmod JA SPI master (the display's), #DEV_SPI1 the Pmod JB one (SD card).
 * #DEV_IRQ_SWITCH and #DEV_IRQ_BUTTON are not peripherals: they choose which
 * core(s) receive the switch and button interrupts.
 */
typedef enum {
    DEV_UART    = 0,
    DEV_LED     = 1,
    DEV_SWITCH  = 2,
    DEV_BUTTON  = 3,
    DEV_SEG7    = 4,
    DEV_SPI     = 5,
    DEV_SPI1    = 6,
    DEV_JA_GPIO = 7,
    DEV_I2C     = 8,
    DEV_SPICFG  = 9,
    DEV_IRQ_SWITCH = 10,   /**< Owner of the switch interrupt (IRQ 3). */
    DEV_IRQ_BUTTON = 11,   /**< Owner of the button interrupt (IRQ 4). */
} io_dev_t;

/** Who may use a peripheral (or receive an interrupt). */
enum {
    NO_CORE = 0,   /**< Nobody. As an interrupt route: the interrupt goes nowhere. */
    CORE0   = 1,   /**< Core 0 only. */
    CORE1   = 2,   /**< Core 1 only. */
    SHARED  = 3,   /**< Both cores; their accesses take turns. */
};

/** One entry of the ownership table passed to ipc_setup(). */
typedef struct {
    uint8_t dev;     /**< An #io_dev_t value. */
    uint8_t owner;   /**< #CORE0, #CORE1, #SHARED, or #NO_CORE. */
} io_owner_t;

/* ---- which core -------------------------------------------------------- */

/**
 * @brief Number of the core executing this call.
 * @return 0 or 1.
 */
static inline uint32_t core_id(void)
{
    return IPC->CORE_ID;
}

/* ---- hardware locks ------------------------------------------------------ */

/**
 * @brief Try to take a hardware lock, without waiting.
 *
 * A lock is not recursive: if either core, including this one, already holds
 * it, the call fails. Spin on it with a timeout if you must wait. Locks 0..3
 * are reserved for the SDK.
 *
 * @param n Lock number, 0..15.
 * @return 1 if this call acquired the lock, 0 if it is already held.
 */
static inline int lock_try(unsigned n)
{
    /* The read is the whole operation: it tests and sets in the one bus
     * transaction the block's arbiter gives it. */
    return IPC->LOCK[n & 15u] != 0;
}

/**
 * @brief Release a hardware lock.
 *
 * Releasing a lock this core does not hold is refused by the hardware: it
 * sets bit @p n of the block's LOCK_ERR register and changes nothing.
 *
 * @param n Lock number, 0..15.
 */
static inline void lock_release(unsigned n)
{
    IPC->LOCK[n & 15u] = 0;
}

/**
 * @brief Take the first free lock above the SDK's reserved four.
 *
 * Claiming is acquiring: the lock stays held by this core until it calls
 * lock_release(). Two cores claiming at once never get the same lock.
 *
 * @return The lock number (4..15), or #IPC_ERR_BUSY if all twelve are held.
 */
int lock_claim_unused(void);

/* ---- FIFOs ------------------------------------------------------------------ */

/**
 * @brief Test whether the other core's receive FIFO has room.
 *
 * Check before fifo_send(): a push to a full FIFO is dropped and sets the
 * sticky overflow flag.
 *
 * @return Nonzero if a word can be sent.
 */
static inline int fifo_can_send(void)
{
    return (IPC->FIFO_ST & IPC_FIFO_TX_RDY) != 0;
}

/**
 * @brief Push one 32-bit word to the other core's receive FIFO.
 * @param w Word to send.
 */
static inline void fifo_send(uint32_t w)
{
    IPC->FIFO_WR = w;
}

/**
 * @brief Test whether this core's receive FIFO holds a word.
 * @return Nonzero if fifo_recv() has something to return.
 */
static inline int fifo_has_data(void)
{
    return (IPC->FIFO_ST & IPC_FIFO_RX_VLD) != 0;
}

/**
 * @brief Pop one word from this core's receive FIFO.
 *
 * Check fifo_has_data() first: popping an empty FIFO returns 0 and sets the
 * sticky underflow flag.
 *
 * @return The word.
 */
static inline uint32_t fifo_recv(void)
{
    return IPC->FIFO_RD;
}

/* ---- doorbell ----------------------------------------------------------------- */

/**
 * @brief Ring the other core's doorbell.
 *
 * Sets bits in the other core's pending register and, if that core enabled
 * them, raises its interrupt 7. Bit 0 is reserved for the SDK.
 *
 * @param mask Doorbell bits to set.
 */
static inline void db_ring(uint32_t mask)
{
    IPC->DB_SET = mask;
}

/**
 * @brief Read this core's pending doorbell bits.
 * @return One bit per doorbell.
 */
static inline uint32_t db_pending(void)
{
    return IPC->DB_PEND;
}

/**
 * @brief Clear pending doorbell bits of this core.
 *
 * Clear first, then handle: a bit rung again meanwhile is not lost.
 *
 * @param mask Bits to clear.
 */
static inline void db_clear(uint32_t mask)
{
    /* Write 1 to clear. */
    IPC->DB_PEND = mask;
}

/* ---- ordering ------------------------------------------------------------------- */

/**
 * @brief Compiler barrier: stores before it are issued before stores after it.
 *
 * Both cores are in order and nothing shared is cached, so a compiler barrier
 * is all the hardware needs. Place one between writing shared data and
 * publishing it, and between seeing the flag and reading the data. This is a
 * macro so that it is a true barrier at the call site.
 */
#define ipc_barrier() __asm__ volatile ("" ::: "memory")

/* ---- core 1 control (core 0 only) --------------------------------------------- */

/**
 * @brief Put core 1 into reset.
 *
 * The stop takes effect once core 1 has no peripheral access in flight (a
 * UART, SPI or I2C data write waiting for its byte is allowed to finish).
 * This call waits for that, up to 100 ms. Stopping core 1
 * releases its locks and empties its receive FIFO and doorbell bits.
 *
 * Anything core 1 left in the mailbox RAM stays, including upper-layer
 * objects: a mutex_t core 1 held stays held by core 1 forever, and a
 * restarted core 1 does not re-initialise it. A program that stops and
 * restarts core 1 needs its own convention for re-initialising shared
 * objects in between.
 *
 * @return #IPC_OK with core 1 held, #IPC_ERR_TIMEOUT with the stop still
 *         pending, or #IPC_ERR_NOT_CORE0.
 */
int core1_stop(void);

/**
 * @brief Assign peripherals, lock the assignment, and start core 1.
 *
 * Call once from core 0, before core 1 runs anything. Peripherals and
 * interrupts the table does not name stay with core 0. The table is applied
 * and locked before core 1 is released, so core 1 never runs with an
 * assignment that can still change. The assignment stays locked even if
 * core 1 then fails to start.
 *
 * @param owners Table of @p n entries.
 * @param n      Number of entries.
 * @param fn     Function core 1 runs. It must not return (if it does, core 1
 *               parks).
 * @return #IPC_OK once core 1 has reported it started; #IPC_ERR_ARG (nothing
 *         written) for an unknown device or an owner above #SHARED;
 *         #IPC_ERR_LOCKED (nothing written) if this is not the first call
 *         since reset (use core1_start() to restart core 1);
 *         #IPC_ERR_TIMEOUT as for core1_start(); #IPC_ERR_NOT_CORE0 when
 *         called on core 1.
 */
int ipc_setup(const io_owner_t *owners, unsigned n, void (*fn)(void));

/**
 * @brief Start core 1 on a function, restarting it if it already runs.
 *
 * The peripheral assignment is not touched. Use this to restart core 1 after
 * ipc_setup(), or to start it in a program that gives it no peripherals. An
 * earlier run is stopped first, as core1_stop() does.
 *
 * @param fn Function core 1 runs. It must not return.
 * @return #IPC_OK once core 1 has reported it started; #IPC_ERR_TIMEOUT if it
 *         did not within 10 ms (core 1 is put back into
 *         reset) or an earlier run could not be stopped; #IPC_ERR_NOT_CORE0
 *         when called on core 1.
 */
int core1_start(void (*fn)(void));

/* ---- the SDK's reserved numbers ------------------------------------------- */

/** Hardware lock used by the mutex functions. Reserved: do not take it. */
#define IPC_LOCK_MUTEX  0u
/** Hardware lock used by the semaphore functions. Reserved. */
#define IPC_LOCK_SEM    1u
/** Hardware lock used by the queue functions. Reserved. */
#define IPC_LOCK_QUEUE  2u
/** Hardware lock used by the message pool. Reserved. */
#define IPC_LOCK_MSG    3u
/** Doorbell bit the SDK rings to wake sleeping calls. Reserved: do not ring it. */
#define IPC_EV_SYNC     (1u << 0)

/* ---- mutex ------------------------------------------------------------------ */

/**
 * @brief A non-recursive mutex for data written by both cores.
 *
 * Place it in shared memory (`__SHARED_BSS`) and let one core, normally core 0
 * before it starts core 1, call mutex_init() on it before both use it. The
 * number of mutexes is limited by shared memory, not by the 16 hardware locks.
 * Treat the fields as read-only diagnostics.
 */
typedef struct {
    volatile uint32_t held;      /**< 1 while taken. */
    volatile uint32_t owner;     /**< core_id() of the holder while held. */
    volatile uint32_t contended; /**< Tries that found it held by the other core. */
} mutex_t;

/**
 * @brief Initialise a mutex as free.
 * @param m Mutex to initialise.
 */
void mutex_init(mutex_t *m);

/**
 * @brief Try to lock a mutex, without sleeping.
 * @param m Mutex to lock.
 * @return #IPC_OK and the mutex is now this core's; #IPC_ERR_BUSY if the other
 *         core holds it (or the SDK's internal lock could not be taken, which
 *         does not happen in a correct system); #IPC_ERR_RECURSE if this core
 *         already holds it. The mutex is untouched on failure.
 */
int mutex_try_lock(mutex_t *m);

/**
 * @brief Lock a mutex, waiting up to a timeout.
 * @param m       Mutex to lock.
 * @param timeout Longest wait in clock cycles; #IPC_TIMEOUT_TRY for one attempt.
 * @return #IPC_OK, #IPC_ERR_RECURSE (this core already holds it; never worth
 *         waiting out), or #IPC_ERR_TIMEOUT.
 */
int mutex_lock(mutex_t *m, uint32_t timeout);

/**
 * @brief Unlock a mutex and wake a waiter on the other core.
 * @param m Mutex to unlock.
 * @return #IPC_OK, or #IPC_ERR_NOT_OWNER if this core does not hold it (the
 *         mutex is unchanged).
 */
int mutex_unlock(mutex_t *m);

/**
 * @brief Find out who holds a mutex.
 * @param m Mutex to inspect.
 * @return 0 or 1 (a core number), -1 if it is free, or #IPC_ERR_BUSY if it
 *         could not be read.
 */
int mutex_owner(mutex_t *m);

/* ---- semaphore ----------------------------------------------------------- */

/**
 * @brief A counting semaphore: post adds one, wait takes one when available.
 *
 * Place it in shared memory and initialise it with sem_init() before use.
 * Treat the fields as read-only diagnostics.
 */
typedef struct {
    volatile uint32_t count;     /**< Posts not yet consumed. */
    volatile uint32_t posts;     /**< Posts ever made, consumed or not. */
} semaphore_t;

/**
 * @brief Initialise a semaphore.
 * @param s       Semaphore to initialise.
 * @param initial Starting count.
 */
void sem_init(semaphore_t *s, uint32_t initial);

/**
 * @brief Add one to the count and wake a waiter on the other core.
 *
 * Never sleeps, so it is safe in an interrupt handler. A post whose
 * #IPC_ERR_BUSY result is ignored is lost: the count was not incremented and
 * nobody was woken.
 *
 * @param s Semaphore to post.
 * @return #IPC_OK, or #IPC_ERR_BUSY if the SDK's internal lock could not be
 *         taken (does not happen in a correct system).
 */
int sem_post(semaphore_t *s);

/**
 * @brief Try to take one, without sleeping.
 * @param s Semaphore to take from.
 * @return #IPC_OK, or #IPC_ERR_EMPTY if the count is 0.
 */
int sem_try_wait(semaphore_t *s);

/**
 * @brief Take one, waiting up to a timeout for a post.
 *
 * A same-core producer posting from an interrupt handler wakes the wait too.
 *
 * @param s       Semaphore to take from.
 * @param timeout Longest wait in clock cycles.
 * @return #IPC_OK or #IPC_ERR_TIMEOUT.
 */
int sem_wait(semaphore_t *s, uint32_t timeout);

/* ---- queue ----------------------------------------------------------------- */

/**
 * @brief A queue of fixed-size items, in storage you provide.
 *
 * Place the queue and its storage in shared memory (`__SHARED_BSS`). Items
 * are copied by value, `item_words` 32-bit words each, so a queue item is a
 * plain value and not a pointer into someone's stack. The depth must be a
 * power of two. Safe for several pushers and poppers per core, including
 * interrupt handlers. Treat the fields as read-only diagnostics.
 */
typedef struct {
    volatile uint32_t head;      /**< Index of the next slot to pop. */
    volatile uint32_t tail;      /**< Index of the next slot to push. */
    volatile uint32_t lost;      /**< Pushes dropped because the queue was full. */
    uint32_t depth;              /**< Number of slots. */
    uint32_t idx_mask;           /**< `depth - 1`. */
    uint32_t item_words;         /**< Size of one item in 32-bit words. */
    uint32_t *slots;             /**< Storage: `depth * item_words` words. */
} queue_t;

/**
 * @brief Initialise a queue.
 * @param q          Queue to initialise.
 * @param slots      Storage for `depth * item_words` words, word aligned, in
 *                   shared memory.
 * @param depth      Number of items it holds; a power of two.
 * @param item_words Size of one item in 32-bit words.
 */
void queue_init(queue_t *q, void *slots, uint32_t depth, uint32_t item_words);

/**
 * @brief Try to copy an item into the queue, without sleeping.
 * @param q    Queue to push into.
 * @param item Item to copy, `item_words` words.
 * @return #IPC_OK, #IPC_ERR_FULL if there is no free slot (counted in
 *         `lost`), or #IPC_ERR_BUSY if the SDK's internal lock could not be
 *         taken.
 */
int queue_try_push(queue_t *q, const void *item);

/**
 * @brief Try to copy an item out of the queue, without sleeping.
 * @param q    Queue to pop from.
 * @param item Receives the item, `item_words` words.
 * @return #IPC_OK, or #IPC_ERR_EMPTY if the queue is empty.
 */
int queue_try_pop(queue_t *q, void *item);

/**
 * @brief Copy an item in, waiting up to a timeout for a free slot.
 * @param q       Queue to push into.
 * @param item    Item to copy.
 * @param timeout Longest wait in clock cycles.
 * @return #IPC_OK or #IPC_ERR_TIMEOUT.
 */
int queue_push(queue_t *q, const void *item, uint32_t timeout);

/**
 * @brief Copy an item out, waiting up to a timeout for one to arrive.
 * @param q       Queue to pop from.
 * @param item    Receives the item.
 * @param timeout Longest wait in clock cycles.
 * @return #IPC_OK or #IPC_ERR_TIMEOUT.
 */
int queue_pop(queue_t *q, void *item, uint32_t timeout);

/* ---- the SDK's half of the mailbox RAM -------------------------------------- */

/** Base of the SDK's half of the mailbox RAM (`0x60001000`). Leave it alone. */
#define IPC_SDK_MBOX     (MBOX_BASE + 0x1000u)
/** The message pool's free-list header. */
#define IPC_POOL         ((ipc_pool_t *)IPC_SDK_MBOX)
/** The log ring used by ipc_log() and ipc_log_drain(). */
#define IPC_RING         ((ipc_ring_t *)(IPC_SDK_MBOX + 0x010u))
/** Size of the log ring's buffer in bytes; a power of two. */
#define IPC_RING_SIZE    1024u
/** The message pool's blocks. */
#define IPC_MSG_BLOCKS   ((msg_t *)(IPC_SDK_MBOX + 0x440u))
/** Number of blocks in the message pool. */
#define IPC_MSG_COUNT    47u

/* ---- message pool --------------------------------------------------------- */

/** Free-list terminator inside the pool. */
#define IPC_MSG_NONE     0xFFFFFFFFu
/**
 * Top byte of a FIFO word that carries a pool block number. A program that
 * also puts its own words on the FIFO must leave the top byte 0xC1 to the pool.
 */
#define IPC_MSG_MARK     0xC1000000u
/** Payload capacity of one message block, in 32-bit words. */
#define MSG_DATA_WORDS   14u

/**
 * @brief One fixed-size block of the message pool.
 *
 * For handing the other core a buffer too big for a queue item. A block
 * belongs to exactly one core at a time: the sender gives it up in
 * msg_send(), and the receiver owns it until msg_free(). Its contents
 * therefore need no lock.
 */
typedef struct {
    uint32_t id;                 /**< Sender's tag; the pool never looks at it. */
    uint32_t len;                /**< Payload words used, at most #MSG_DATA_WORDS. */
    uint32_t data[MSG_DATA_WORDS]; /**< Payload. */
} msg_t;

/** Message pool bookkeeping. Internal; do not touch. */
typedef struct {
    volatile uint32_t free_head; /**< Index of the first free block, or #IPC_MSG_NONE. */
    volatile uint32_t free_count;/**< Number of free blocks. */
} ipc_pool_t;

/** Single-producer, single-consumer byte ring (the log ring). */
typedef struct {
    volatile uint32_t head;      /**< Producer's count of bytes written. */
    volatile uint32_t tail;      /**< Consumer's count of bytes taken. */
    volatile uint8_t  buf[IPC_RING_SIZE]; /**< Storage. */
} ipc_ring_t;

_Static_assert(sizeof(ipc_pool_t) <= 0x10u, "ipc pool must fit below the ring");
_Static_assert(0x10u + sizeof(ipc_ring_t) <= 0x440u, "ipc ring must end below the message blocks");

/**
 * @brief Make every pool block free.
 *
 * Call once from core 0 before core 1 runs. Call again only if no block can
 * be in flight: it frees every block, so a message still travelling would be
 * freed while its sender thinks it gave it away.
 */
void msg_pool_setup(void);

/**
 * @brief Number of a pool block.
 * @param m A block of the pool.
 * @return 0..#IPC_MSG_COUNT-1.
 */
static inline uint32_t msg_index(const msg_t *m)
{
    /* Also what msg_send() puts in the FIFO word. */
    return (uint32_t)(m - IPC_MSG_BLOCKS);
}

/**
 * @brief Take a block from the pool. Safe in an interrupt handler.
 *
 * The block's contents are the caller's to fill; nothing is initialised.
 *
 * @return A block, or NULL if the pool is empty (or the SDK's internal lock
 *         could not be taken: retry).
 */
msg_t *msg_alloc(void);

/**
 * @brief Give a block to the other core.
 *
 * The block's index goes down the FIFO as one word, tagged with
 * #IPC_MSG_MARK. After a successful send the block is no longer yours.
 *
 * @param m Block to send, from msg_alloc() or msg_recv().
 * @return #IPC_OK; #IPC_ERR_BUSY if the other core's FIFO is full (nothing
 *         was sent, the block is still yours: retry or keep it);
 *         #IPC_ERR_ARG if @p m is not a pool block.
 */
int msg_send(msg_t *m);

/**
 * @brief Decode a FIFO word into the block it names.
 *
 * For programs that read the FIFO themselves with fifo_recv().
 *
 * @param w A word from fifo_recv().
 * @return The block, or NULL if the word is not a pool block number.
 */
static inline msg_t *msg_from_word(uint32_t w)
{
    /* The decoding half of msg_send(); msg_recv() is this plus the pop. */
    if ((w & 0xFF000000u) != IPC_MSG_MARK)
        return 0;
    uint32_t i = w & 0xFFFFFFu;
    if (i >= IPC_MSG_COUNT)
        return 0;
    return &IPC_MSG_BLOCKS[i];
}

/**
 * @brief Take the next block the other core sent. Safe in an interrupt handler.
 *
 * Never waits, so a receiver can drain its FIFO in a loop until NULL. The
 * block is this core's now; release it with msg_free().
 *
 * @return A block, or NULL if the FIFO is empty (or holds a word that is not a
 *         pool block).
 */
msg_t *msg_recv(void);

/**
 * @brief Return a block to the pool, from either core.
 *
 * Only free a block this core owns (received and not sent on, or allocated and
 * not sent). Freeing a block that is in flight hands it to the other core
 * twice.
 *
 * @param m Block to free.
 * @return #IPC_OK, #IPC_ERR_ARG if @p m is not a pool block, or #IPC_ERR_BUSY
 *         if the SDK's internal lock could not be taken (nothing was freed).
 */
int msg_free(msg_t *m);

/* ---- log ring ------------------------------------------------------------- */

/**
 * @brief Initialise a byte ring.
 *
 * Call it on #IPC_RING from core 0 before core 1 runs.
 *
 * @param r Ring to initialise.
 */
static inline void ring_init(volatile ipc_ring_t *r)
{
    r->head = 0;
    r->tail = 0;
    ipc_barrier();
}

/**
 * @brief Producer side: store one byte.
 *
 * Takes no lock: exactly one core may put and exactly one core may get. Never
 * blocks; a full ring drops the byte.
 *
 * @param r Ring.
 * @param c Byte to store.
 * @return 1 if stored, 0 if the ring was full and the byte is gone.
 */
static inline int ring_put(volatile ipc_ring_t *r, char c)
{
    uint32_t h = r->head;
    if ((uint32_t)(h - r->tail) >= IPC_RING_SIZE)
        return 0;
    r->buf[h & (IPC_RING_SIZE - 1u)] = (uint8_t)c;
    ipc_barrier();                       /* the byte before the count that publishes it */
    r->head = h + 1;
    return 1;
}

/**
 * @brief Consumer side: take one byte.
 * @param r Ring.
 * @param c Receives the byte.
 * @return 1 if a byte was taken, 0 if the ring is empty.
 */
static inline int ring_get(volatile ipc_ring_t *r, char *c)
{
    uint32_t t = r->tail;
    if (t == r->head)
        return 0;
    *c = (char)r->buf[t & (IPC_RING_SIZE - 1u)];
    ipc_barrier();                       /* the byte before the count that releases it */
    r->tail = t + 1;
    return 1;
}

/**
 * @brief Core 1's console: put a byte in the SDK's log ring.
 *
 * Core 1 normally has no UART, so it logs here and core 0 drains the ring
 * with ipc_log_drain(). Never blocks; a full ring drops the byte.
 *
 * @param c Byte to log.
 */
static inline void ipc_log(char c)
{
    /* The fixed IPC_RING instance, set up by ring_init(). */
    ring_put(IPC_RING, c);
}

/**
 * @brief Core 0's half: write the log ring out through the UART.
 *
 * Drains until the ring is empty, which takes one UART byte time per byte,
 * so call it between other work rather than in a tight loop.
 *
 * @return Number of bytes written during this call.
 */
unsigned ipc_log_drain(void);

#endif /* IPC_H */
