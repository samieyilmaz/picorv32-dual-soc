# Dual-core design

**Status: implemented** ([plan](dual-core-plan.md)). This page records what was
actually built: two identical CPU tiles, the flash miss arbiter, the
shared-slave arbiters, the IPC block, the mailbox RAM, the dual-ported boot ROM
with core1's start-up stub, `.shared`/`.shared_bss`, `core1_entry`, both API
layers in `fw/sdk/hal/ipc/ipc.h` (the lower one in steps 3-4, the upper one -- mutex,
semaphore, queue, message pool, log ring -- in step 5), the peripheral access
mask with IRQ routing and the `gpio_out` aliases, and the two-core programs of
`fw/examples/dualcore/` under `make simdual`. The IPC register map below is the
one in `rtl/ipc.v`, and the section numbers that follow are the as-built ones.

## Goals

- Two cores **identical in capability**: same CPU, same kinds of memory, both
  able to reach the flash, every peripheral and the communication block.
- **Share as little as possible.** Everything on the performance path (RAM,
  heap, flash cache) is private to each core, so neither core sets the other's
  speed.
- Hardware synchronisation, because picorv32 has **no atomic instructions** (no
  A extension at all, not merely disabled).
- **Optional.** After reset the system behaves exactly like today's single-core
  SoC; the existing bootloader, `tools/isp.py` and every example run unchanged.

Not goals: an operating system, cache coherence, memory protection beyond the
peripheral access mask, symmetric multiprocessing of one program across both
cores.

## Overview

```
 ┌──────────────────── tile 0 ─────────────────────┐   ┌──────────────────── tile 1 ─────────────────────┐
 │ picorv32 rv32im                                 │   │ picorv32 rv32im                                 │
 │   │                                             │   │   │                                             │
 │ local decode ─┬─► private RAM   32 KB           │   │ local decode ─┬─► private RAM   32 KB           │
 │               ├─► private heap  32 KB           │   │               ├─► private heap  32 KB           │
 │               ├─► flash cache    8 KB  (RO)     │   │               ├─► flash cache    8 KB  (RO)     │
 │               ├─► BUSFAULT, IRQ timer (own)     │   │               ├─► BUSFAULT, IRQ timer (own)     │
 │               └─► to uncore ──────────┐         │   │               └─► to uncore ──────────┐         │
 └───────────────────────────────────────┼─────────┘   └───────────────────────────────────────┼─────────┘
                    cache misses ───┐    │                         cache misses ───┐           │
                                    │    ▼                                         │           ▼
 ┌──────────────────────────────────┼──────────────────── uncore (shared) ─────────┼───────────────────────┐
 │                                  │                                              │                       │
 │   boot ROM 8 KB, read-only, dual-port (one port per tile, no arbiter)                                   │
 │   IPC block: CORE_ID, 16 hardware locks, 2 FIFOs, doorbell, core1 run/entry, IRQ routing, access mask  │
 │   mailbox RAM 8 KB (one 2:1 arbiter)                                                                    │
 │   peripherals: UART, LED, SW, BTN, 7SEG, SPI(JA), JA-GPIO, SPI1(JB), I2C (one 2:1 arbiter each)         │
 │                                  │                                              │                       │
 │                                  └──────► miss arbiter (round robin) ◄──────────┘                       │
 │                                                  │                                                      │
 │                                              spimemio  ◄── SPICFG bit-bang (bootloader only)            │
 └──────────────────────────────────────────────────┼──────────────────────────────────────────────────────┘
                                                    ▼
                                        QSPI flash 4 MB (read-only at run time)
```

The two tiles are two instances of one module; the only differences are two
parameters, the reset vector and the reset default (below).

## Decisions

| Topic | Decision |
|---|---|
| Cores | two identical tiles, roles in software |
| Boot owner | **always core0**; core1 starts held in reset and is released by core0 |
| Private per tile | RAM, heap, read-only flash cache, BUSFAULT, timer, IRQ inputs |
| Shared | IPC block, mailbox RAM, boot ROM (dual-port), flash controller, peripherals |
| Flash | **read-only at run time**; only the hardware bootloader writes it, while both tiles are held in reset |
| Cache coherence | not needed: flash never changes while caches are warm |
| Heap | private per core, no lock; objects cross cores through a message pool in the mailbox |
| Synchronisation | 16 hardware locks `LOCK[n]` (read = acquire, write = release); user-level `mutex`, `semaphore`, `queue` built on them |
| Messaging | two 32-word FIFOs with IRQ, a doorbell, shared mailbox RAM |
| Shared data | `.shared` (initialised, copied from flash) and `.shared_bss` (zeroed) in the mailbox RAM, both set up by core0 only |
| User API | two layers: `mutex`/`semaphore`/`queue` (recommended); raw locks, FIFOs, doorbell (advanced), with numbers reserved for the SDK |
| Peripherals | statically owned per application, enforced by an access mask with a lock bit |
| core1 vs core0 | core1 cannot reset or stop core0 |

## Address map (identical in both cores' views)

| Address | Size | Target | Private / shared |
|---|---|---|---|
| `0x08000000` | 2 MB | flash window, through the tile's own cache | private cache, shared flash |
| `0x1FFF0000` | 8 KB | boot ROM | shared, read-only |
| `0x20000000` | 32 KB | RAM: IRQ header, `.data`, `.bss`, stack | **private** |
| `0x30000000` | 32 KB | heap | **private** |
| `0x40000000`–`0x40023FFF` | | peripherals, as today | shared, access mask |
| `0x40030000` | 4 KB | IPC block | shared |
| `0x60000000` | 8 KB | mailbox RAM: `0x60000000`–`0x60000FFF` the app's `.shared`/`.shared_bss` (4 KB), `0x60001000` up the IPC layer's own region ([below](#shared-data)) | shared |
| `0xE000ED00` | 16 B | BUSFAULT | **private** |

The same address meaning a different physical memory per core is deliberate:
both cores run one firmware image with one linker script. Its consequence:

> **Every global variable exists once per core.** A plain `static int x;` in
> shared code is two independent variables. Anything meant to be shared must be
> placed in the mailbox RAM explicitly, with the `__SHARED` attribute (see
> [Shared data](#shared-data)).

## Boot sequence

```
power-on / btnC
  │
  ├─ rtl/bootfsm.v: both tiles held in reset, 2 s ISP window, boot decision
  │     └─ releases core0 → boot ROM 0x1FFF0000, the trampoline
  │           └─ app Reset_Handler → main()
  │                 └─ ipc_setup(owners, n, core1_main)
  │                       1. write the peripheral access mask
  │                       2. set the lock bit (mask fixed until reset)
  │                       3. CORE1_ENTRY ← &core1_entry ;  CORE1_RUN ← 1
  │                       4. wait for C1_STATUS.started
  │
  └─ core1: held in reset ............................ released at step 3
              └─ boot ROM stub (core1's reset vector)
                    ├─ C1_STATUS.started ← 1
                    └─ jump CORE1_ENTRY → core1 startup
                          (sp/gp, copy IRQ header + .data from flash into its
                           own RAM, zero .bss, then core1_main())
```

- core0's reset vector is `0x1FFF0000` (the trampoline: the hardware bootloader,
  `rtl/bootfsm.v`, holds both tiles in reset and releases core0 into it once it
  has decided to boot the app); core1's is a 20-byte stub in the last 256 bytes
  of the same boot ROM, `0x1FFF1F00` (both in `fw/boot/trampoline.S`, pinned and
  asserted by `fw/boot/trampoline.ld`). Both are fixed parameters of `rtl/soc.v`.
  The stub uses registers only: no stack, no RAM, nothing core0 owns.
- Which C function core1 runs is not an argument. `core1_start(fn)` stores `fn` in
  `ipc_core1_fn`, one word of `.shared_bss`, before releasing core1, and points
  `CORE1_ENTRY` at `core1_entry`, which reads the word back after its start-up. A
  shared word rather than a FIFO word, so the user's own FIFO protocol is not
  disturbed and a restart needs no special handling. `core1_entry` does not call
  `SystemInit()`, which is core0's one-time system set-up.
- If `ipc_setup` is never called, core1 stays in reset forever and the system is
  today's single-core SoC.
- core0 can put core1 back into reset by writing `CORE1_RUN ← 0`. If core1 is
  stalled inside a peripheral transfer, the stop waits until that one access has
  finished (see [IPC block](#ipc-block)); `core1_start` on a running core1 stops it
  first.

## Interconnect

- Each tile decodes locally. Private slaves (RAM, heap, cache, BUSFAULT) answer
  inside the tile with no arbitration.
- Shared slaves each have their own **2:1 round-robin arbiter**. Two cores
  reaching *different* shared slaves proceed in parallel; reaching the *same*
  one, one waits. Round robin means neither core can starve the other.
- The bus protocol is picorv32's `valid/ready`; a waiting core simply sees
  `mem_ready` low. Peripherals that stall today (SPI/I2C/UART data writes)
  stall only the core using them.
- Because every access to a shared slave goes through its arbiter one at a
  time, a single register read is atomic. The hardware locks rely on this.
- Memory ordering needs no hardware support: the cores are in-order, nothing
  shared is cached, and each shared slave serves one access at a time. Software
  needs only `volatile` / compiler barriers.

## Flash and caches

- Each tile has its own 8 KB, 4-way, read-only `flash_cache`. Their misses meet
  at a round-robin arbiter in front of the single `spimemio`.
- The caches never go stale: flash is not written while they hold data.
- **Only writer:** the hardware bootloader (`rtl/bootfsm.v`), bit-banging through
  `SPICFG`, while both tiles are held in reset and the caches are empty.
- Cost of private caches: hot lines of shared code sit in both caches, and both
  cores fetch at start-up. Enabling quad SPI later would shorten every miss for
  both.

## Heap and shared data

- `malloc` uses each core's private heap; `__malloc_lock` stays empty.
- The mailbox RAM's **upper half** (`0x60001000`–`0x60001FFF`, the same for both
  cores, laid out in `fw/sdk/hal/ipc/ipc.h`) holds the IPC layer's own structures:
  1. the **log ring** (`ipc_ring_t` at `+0x010`): a lock-free
     single-producer/single-consumer ring, 1 KB of buffer, which core1 logs
     through and core0 drains to the UART (`ipc_log()` / `ipc_log_drain()`);
  2. the **message pool** (`ipc_pool_t` at `+0x000`, blocks from `+0x440`):
     47 fixed 64-byte blocks (`msg_t`, 8-byte header + 14 payload words),
     whose free list is the blocks themselves -- a free block's first word is
     the next free block's index -- guarded by the reserved `IPC_LOCK_MSG`.
     The lower half (`0x60000000`–`0x60000FFF`) stays the application's
     `.shared`/`.shared_bss`, and the linker script asserts they do not
     overflow into the SDK half.

```
sender                                   receiver (IRQ 6 handler)
  m = msg_alloc()     lock, pop free       while ((m = msg_recv()) != NULL) {
  fill *m             mailbox RAM              handle(m)
  msg_send(m)   ───── FIFO + IRQ 6 ────►       msg_free(m)    lock, push free
                                           }
```

A block belongs to exactly one core at a time: the sender gives it up at
`msg_send`, the receiver owns it until `msg_free`. Its contents therefore need
no lock; only the free list does. `msg_send` puts the block's index down the
FIFO as one word, tagged in the top byte (`IPC_MSG_MARK`), so the receiver can
distinguish it from any other word a program puts on the same FIFO.

### Shared data

The mailbox RAM holds two linker sections, the shared counterparts of `.data`
and `.bss`:

| Section | Holds | VMA | LMA | At start-up |
|---|---|---|---|---|
| `.shared` | shared variables with an initial value | mailbox RAM | flash | **copied** from flash by core0 |
| `.shared_bss` | shared variables without one (zero) | mailbox RAM | none | **zeroed** by core0 |

`__SHARED int mode = 3;` therefore works as written. Both sections exist on
purpose: with only a `NOLOAD` section, an initialiser written by the user would be
**silently discarded** by the linker. `__SHARED_BSS` places a variable that needs
no initial value in `.shared_bss`, saving its bytes in flash.

```
.shared 0x60000000 : ALIGN(4) {
    _sshared = .;  *(.shared .shared.*)  . = ALIGN(4);  _eshared = .;
} > SHARED AT > FLASH
_shared_load_start = LOADADDR(.shared);

.shared_bss (NOLOAD) : ALIGN(4) {
    _sshared_bss = .;  *(.shared_bss .shared_bss.*)  . = ALIGN(4);  _eshared_bss = .;
} > SHARED
```

Rules:

- **Only core0 initialises them**, in its `Reset_Handler`, before `main()` and so
  before core1 can run: the same copy and zero loops as `.data`/`.bss`, with the
  symbols above. Nothing races, so no lock is needed.
- **core1's start-up never touches them.** Otherwise each time core0 restarted
  core1, the shared state would be reset under core0's feet.
- The mailbox RAM is a block RAM that a `btnC` reset does not clear, so without
  this step it would hold the previous run's contents.
- The two sections must stop at the SDK's half (`picorv_soc.ld` asserts
  `_eshared_bss <= 0x60001000`): the upper half is the IPC layer's fixed
  region, which the linker does not place and so cannot otherwise see.
- Structures that need more than zero or a constant (the message pool's free
  list, the ring's indices) are built by the layer's own setup calls
  (`msg_pool_setup()`, `ring_init()`), which core0 calls before it starts
  core1 -- explicitly, not from `ipc_setup`: a program that uses neither
  never touches the region, and a later restart cannot silently free blocks
  still in flight.

## Synchronisation

**What the hardware guarantees**

- An aligned 32-bit read or write to shared memory is atomic: one bus
  transaction, served alone by the slave's arbiter. Misaligned accesses already
  trap (`CATCH_MISALIGN`).
- Byte and halfword writes do not disturb neighbouring bytes (the block RAM is
  byte-write-enabled).
- Order is preserved: the cores are in-order with one memory access in flight,
  a store is complete when `mem_ready` rises, and nothing shared is cached, so a
  core's writes become visible in program order.
- **Not guaranteed:** read-modify-write (`x++` is two transactions), multi-word
  values, and anything the **compiler** reorders. Shared variables are
  `volatile` and publication points get a compiler barrier (`ipc_barrier()`).

**Which tool for which case**

| Case | Synchronisation |
|---|---|
| one writer, one reader (a flag, a status) | none: write the data, barrier, then the flag |
| stream in one direction | lock-free ring: only the producer writes `head`, only the consumer `tail` |
| handing over a buffer | message pool: one owner at a time, ownership moves through the FIFO |
| two writers (a counter, a list) | `mutex` |
| "something happened, wake up" | doorbell bit, or `semaphore` |

Ask "is there only one writer?" first; most needs are met without a lock.

**Locks versus doorbell.** A hardware lock answers "may I touch this now?"
(mutual exclusion, ownership, no notification: the other core is not told). The
doorbell answers "something happened, look" (an interrupt in the other core, no
ownership, no protection). Neither can stand in for the other. A PC operating
system's semaphore combines both: an atomic counter plus a wake-up, which on
another core is an inter-processor interrupt. The SDK's `semaphore` is built the
same way from a lock and a doorbell bit.

## User API

Two layers, both in `fw/sdk/hal/ipc/ipc.h` (declared in the header, implemented in `ipc.c` beside it).

**Upper layer, recommended:** the objects live in shared memory the caller
provides (`__SHARED_BSS`); their internal state is guarded by four SDK-reserved
hardware locks, so their number is limited by shared memory, not by the 16
hardware locks.

| Object | Calls | Waiting |
|---|---|---|
| `mutex_t` | `mutex_init(m)`, `mutex_lock(m, timeout)`, `mutex_try_lock(m)`, `mutex_unlock(m)`, `mutex_owner(m)` | sleeps (`__WFI`), woken by the SDK doorbell bit or the timeout alarm |
| `semaphore_t` (counting) | `sem_init(s, n)`, `sem_wait(s, timeout)`, `sem_try_wait(s)`, `sem_post(s)` | same |
| `queue_t` (fixed-size items) | `queue_init(q, slots, depth, item_words)`, `queue_push/pop(q, item, timeout)`, `queue_try_push/try_pop` | same; `depth` must be a power of two |
| message pool | `msg_pool_setup()`, `msg_alloc()`, `msg_send(m)`, `msg_recv()`, `msg_free(m)` | non-blocking |
| log ring | `ring_init(r)`, `ring_put(r, c)`, `ring_get(r, c)`, `ipc_log(c)`, `ipc_log_drain()` | lock-free, non-blocking |

- Every call that can wait takes its timeout in **clock cycles** (`IPC_MS(ms)`
  converts; `IPC_TIMEOUT_TRY`, 0, is one attempt and no sleeping) and returns
  one of the `IPC_*` status codes (`IPC_OK`, `IPC_ERR_TIMEOUT`, `IPC_ERR_BUSY`,
  `IPC_ERR_EMPTY`, `IPC_ERR_FULL`, `IPC_ERR_RECURSE`, `IPC_ERR_NOT_OWNER`).
- While an SDK call holds its reserved lock it masks its own core's interrupts
  and restores them after, so an interrupt handler on the same core can never
  wait for a lock that the code it interrupted is holding. (Inside a handler
  the two maskirq calls are effectively no-ops: picorv32 blocks nested
  interrupts while a handler runs, so the restore cannot re-enable anything
  there.)
- A sleeping call wakes on three things: the other core ringing the reserved
  doorbell bit (every successful unlock, post and push rings it), any
  interrupt line of its own core -- which is what makes the same-core cases
  work, since a producer that is an interrupt handler wakes the `waitirq` by
  being one -- and the **timeout alarm**: `waitirq` would sleep straight past
  a deadline nobody rings, so a sleeping call re-arms the core's own one-shot
  timer with the cycles the deadline has left. That makes the timer the SDK's
  for the duration of a waiting call (a countdown armed before the call is
  held across it and re-armed after, late by the sleep and never lost); the
  alarm's pending bit is latched and cannot be cleared from software, so
  after a timeout the layer's later waits still work and stay deadline-bounded
  but poll instead of sleeping, until the program next takes an interrupt of
  its own.
- Usable inside an interrupt handler: only the calls that never sleep
  (`sem_post`, `mutex_try_lock`, `queue_try_push/try_pop`, `msg_*`,
  `ring_put`, `ipc_log`). They can spin for a reserved lock, bounded
  (`IPC_SDK_LOCK_SPIN`), and report `IPC_ERR_BUSY` if that ever expires. A
  `sem_post` whose `IPC_ERR_BUSY` is ignored is lost.
- `mutex_t` has an owner: locking it twice from the same core reports
  `IPC_ERR_RECURSE` (not recursive), and unlocking from the other core -- or a
  free mutex -- reports `IPC_ERR_NOT_OWNER` and changes nothing.
- Diagnostics: `mutex_owner()` reads the holder under the reserved lock, each
  object counts what it saw (`contended` for a mutex, `posts` for a
  semaphore, `lost` for a queue, `free_count` for the pool), and the
  hardware's `LOCK_STATUS`/`LOCK_OWNER`/`LOCK_ERR` cover the raw locks.
- These objects coordinate the **two cores**. There are no threads within a
  core, so protecting data between a core's main loop and its own interrupt
  handler is done by masking that interrupt.

**Lower layer, advanced:** thin wrappers over the IPC registers, for users who
want deterministic timing and no overhead: `core_id()`, `lock_try(n)`,
`lock_release(n)`, `lock_claim_unused()`, `fifo_send(w)`, `fifo_recv()`,
`fifo_can_send()`, `fifo_has_data()`, `db_ring(mask)`, `db_pending()`,
`db_clear(mask)`, `ipc_barrier()`, `ipc_setup(owners, n, fn)`,
`core1_start(fn)`, `core1_stop()`. The register structure (`IPC_TypeDef`) is
also in `picorv_soc.h`, like every other peripheral. All of it is implemented
(steps 3-5): `lock_claim_unused()` takes the first free lock from 4 up and
returns its number, which is also the claim -- the acquire is the reservation,
and the caller holds the lock until it releases it.

`ipc_setup` (core0, once) writes the ownership table and the interrupt routes,
sets the lock bit and starts core1; it returns an error for an unknown device
or owner (nothing written), for a table that is already locked, and on a start
timeout. `core1_start(fn)` remains, without the table: it starts core1 on
`fn`, restarting it if it is running, with the ownership as locked, which is
the restart after `ipc_setup` (the lock cannot be set twice) and the way to
run core1 with no peripheral at all. Both share one start-up routine.

Numbers reserved so the two layers cannot collide:

| Resource | Reserved for the SDK | Free for the user |
|---|---|---|
| hardware locks | `IPC_LOCK_MUTEX` 0, `IPC_LOCK_SEM` 1, `IPC_LOCK_QUEUE` 2, `IPC_LOCK_MSG` 3 | `LOCK[4..15]`, via `lock_claim_unused()` |
| doorbell bits | bit 0 (`IPC_EV_SYNC`, wakes waiters) | bits 1..31 |
| mailbox RAM | `0x60001000`–`0x60001FFF` (pool, ring -- below) | `0x60000000`–`0x60000FFF` (`.shared`/`.shared_bss`) |

The FIFO is not reserved: it carries any 32-bit word, from a single value or a
command (for example `type << 24 | value`) to the number of a message-pool
block. A pool block's word is tagged in its top byte (`IPC_MSG_MARK`,
`0xC1`), so `msg_recv()` can tell it from the program's own words; a program
that mixes the two leaves that byte to the pool and decodes its own words
itself, with `msg_from_word()` turning a word back into a block pointer.
Messages of several words need a header and must be sent from one context (or
with interrupts masked) so a handler's words cannot land in the middle; the
receiver waits until the whole message is there.

### Examples

Start-up (core0):

```c
static const io_owner_t owners[] = {
    { DEV_UART, CORE0 }, { DEV_SPI1, CORE0 }, { DEV_I2C, CORE0 },
    { DEV_SPI, CORE1 }, { DEV_JA_GPIO, CORE1 }, { DEV_LED, SHARED },
};

int main(void)
{
    ipc_setup(owners, ARRAY_LEN(owners), core1_main);   // structures, mask, lock bit, start core1
    ...
}
```

Publishing data, one writer:

```c
__SHARED_BSS volatile uint32_t calib_ready;
__SHARED_BSS int32_t calib[8];

measure(calib);  ipc_barrier();  calib_ready = 1;             // core0
while (!calib_ready) ;  ipc_barrier();  use(calib);            // core1
```

Two writers, a mutex:

```c
__SHARED mutex_t stats_mutex;
__SHARED_BSS uint32_t frames_total;

mutex_lock(&stats_mutex, TIMEOUT);  frames_total++;  mutex_unlock(&stats_mutex);
```

A short command through the FIFO (core1 receives it in IRQ 6):

```c
if (fifo_can_send()) fifo_send(MSG(MSG_CLEAR_SCREEN, 0));      // core0

__RAMFUNC void IRQ6_IRQHandler(void)                            // core1
{
    while (fifo_has_data()) handle_command(fifo_recv());       // drain: the level IRQ falls by itself
}
```

An event without data (core0 receives it in IRQ 7):

```c
db_ring(EV_FRAME_DONE);                                         // core1

__RAMFUNC void IRQ7_IRQHandler(void)                            // core0
{
    uint32_t ev = db_pending();
    db_clear(ev);                      // clear first, then handle: a new event is not lost
    if (ev & EV_FRAME_DONE) frame_done = 1;
}
```

A large buffer through the message pool:

```c
msg_t *m = msg_alloc();                                         // core0
if (m) { m->y = y; sd_read(m->data, sizeof m->data); msg_send(m); }
/* from here on m belongs to core1 */

msg_t *m = msg_recv();                                          // core1
if (m) { st7789_draw_line(m->y, m->data); msg_free(m); }
```

## IPC block

Base `0x40030000`. Every register is reached through the IPC arbiter
(implemented in step 2: `rtl/ipc.v` behind `rtl/arb2.v`).

| Offset | Register | Access | Function |
|---|---|---|---|
| `0x000` | `CORE_ID` | RO | 0 or 1, the reading core |
| `0x100 + 4n` | `LOCK[n]`, n = 0..15 | read / write | read: 1 = acquired by this read, 0 = already held (by either core, so not recursive); write: release |
| `0x140` | `LOCK_STATUS` | RO | bit n = lock n held |
| `0x144` | `LOCK_OWNER` | RO | bit n = owner of lock n (0/1); 0 while free |
| `0x148` | `LOCK_ERR` | W1C | bit n = released by a core that did not hold it |
| `0x200` | `FIFO_ST` | RO, W1C | see below |
| `0x204` | `FIFO_WR` | WO | push one word to the **other** core's RX FIFO |
| `0x208` | `FIFO_RD` | RO | pop one word from **my** RX FIFO |
| `0x20C` | `FIFO_IE` | RW | bit 0: IRQ 6 enable |
| `0x300` | `DB_SET` | WO | OR the written mask into the **other** core's `DB_PEND` |
| `0x304` | `DB_PEND` | RO, W1C | my pending doorbell bits |
| `0x308` | `DB_IE` | RW | doorbell IRQ mask; IRQ 7 = `|(DB_PEND & DB_IE)` |
| `0x400` | `CORE1_ENTRY` | RW, core0 only | core1's start address |
| `0x404` | `CORE1_RUN` | RW, core0 only | bit 0: 1 = core1 released; read bit 1 `STOPPING`: a stop is pending (below) |
| `0x408` | `C1_STATUS` | RW, core1 only | bit 0 `started`, written by the core1 stub; reads 0 while core1 is held |
| `0x500` | `IRQ_ROUTE` | RW, core0 only, until locked | per routed IRQ, 2 bits {core1, core0}: bits 1:0 switch, 3:2 button; reset `0x5` (both to core0) |
| `0x600 + 4d` | `ACCESS[d]`, d = 0..9 | RW, core0 only, until locked | bits 1:0 {core1, core0}: who may access peripheral d; reset `01` (core0 only) |
| `0x680` | `ACCESS_LOCK` | write 1, sticky, core0 only | freezes `ACCESS` and `IRQ_ROUTE` until reset |

`FIFO_ST` bits: 0 `RX_VLD` (my RX holds data), 1 `TX_RDY` (the other RX is not
full), 2 `TX_OVF` (pushed while full, sticky), 3 `RX_UDF` (popped while empty,
sticky), 13:8 `RX_LVL` (0..32). The FIFOs are 2 × 32 × 32 bits of LUT RAM:
the natural depth of 7-series distributed RAM, so 32 entries cost about the
same logic as 8 (confirmed in synthesis: the IPC block costs about 610 LUTs
in all, and the flow's FIFOs are `ram_style = "distributed"`).

Peripheral numbers d for `ACCESS[d]`: 0 UART, 1 LED, 2 SW, 3 BTN, 4 SEG7, 5 SPI
(JA), 6 SPI1 (JB), 7 JA-GPIO, 8 I2C, 9 SPICFG. Step 4 enforces them in
`rtl/soc.v`; a refused access never reaches the peripheral's arbiter.

Writes by core1 to the core0-only registers are ignored and recorded in core1's
BUSFAULT. The IPC block refuses such an access, and the uncore acknowledges it
exactly like an unmapped one (read 0, write dropped, `ext_unmapped` to the
requesting tile), so the record carries the register's address and the access
kind. The same refusal covers core0 writing `C1_STATUS` and any offset in the
4 KB window that is no register (as an undecoded offset in a peripheral slot
does). Writes to read-only registers, reads of `FIFO_WR`/`DB_SET` (0), and
writes to `ACCESS`/`IRQ_ROUTE` after `ACCESS_LOCK` are ignored without a fault.

Departures from the first draft, made in step 2: a `LOCK[n]` read by the core
that already holds it returns 0, so a recursive acquire is visible rather than
silently "succeeding" twice and then being undone by the first release;
`IRQ_ROUTE`, `ACCESS` and `ACCESS_LOCK` are core0-only, since a mask the
restricted core can rewrite (before the lock) catches none of that core's bugs,
and core0 is the boot owner that sets them in `ipc_setup`; `C1_STATUS` gets a
core1-only write path for the stub.

**core1's side follows its reset.** While `CORE1_RUN` is 0, core1 holds no lock
(its locks are released, otherwise a lock held when core0 stopped it would stay
stuck: core0 may not release it), `started` reads 0, and an access from core1
has no effect (picorv32 can still present one in the first cycle of its reset).
The stop (core1 actually going into reset) also clears core1's RX FIFO,
`DB_PEND`, `FIFO_IE`, `DB_IE` and sticky FIFO flags, once: words and doorbell bits
core0 sends while core1 is held survive until it runs. core0's own RX FIFO is left
for core0 to drain.

**Stopping core1 is a handshake, not an instant.** If core1 is stalled inside a
shared slave's multi-cycle access (a UART/SPI/I2C data write waiting for its byte),
putting it into reset would abandon an access the peripheral has already latched:
the byte still goes out, and a core0 access to the same peripheral arriving
meanwhile could be acknowledged by the orphaned transfer's completion without its
own byte ever being sent. So `CORE1_RUN ← 0` takes effect only when no shared
arbiter is serving core1 an unfinished transaction. Until then `CORE1_RUN` reads
bit 0 = 0, bit 1 = 1 (`STOPPING`); core1 may finish the transaction it has in
flight but its requests to any other shared slave are held back, so the wait is
bounded by one transaction (a byte time at the slowest divider). The clearing
above happens at the real stop. Writing `CORE1_RUN ← 1` while `STOPPING` withdraws
the request. Core1's requests to the shared slaves are also masked outright while
it is in reset (picorv32's `mem_valid` can still be high in the first cycle of its
reset). `core1_stop()` writes 0 and waits for `STOPPING` to clear, with a timeout.

## Peripherals

**Default after reset: every peripheral is accessible to core0 only.** An
application that uses core1 hands peripherals to it in `ipc_setup`, before core1
starts, then locks the assignment. An access by a core the mask does not allow
is acknowledged like an unmapped access (reads return 0, writes are dropped)
and recorded in that core's BUSFAULT. The refusal is made in the uncore before
the peripheral's arbiter, so a refused access never touches the peripheral and
never waits for the other core. The IPC block and the mailbox RAM are always open
to both cores. Following the stop rule (see [IPC block](#ipc-block)), a core 0
write that revokes core 1's bit takes effect for core 1's next access to that
peripheral: one already in flight is let finish.

Device numbers are the `ACCESS` indices: UART 0, LED 1, switches 2, buttons 3,
7-segment 4, SPI (JA) 5, SPI1 (JB) 6, JA GPIO 7, I2C 8, SPICFG 9 (`DEV_*` in
`ipc.h`). Owner values are the stored bits, `{core1, core0}`: `CORE0` 1, `CORE1` 2,
`SHARED` 3. `ipc_setup` takes the interrupt routes in the same table, as
`DEV_IRQ_SWITCH` and `DEV_IRQ_BUTTON` (with `NO_CORE` = 0 for no core at all).

Suggested assignment for a two-core application:

| Peripheral | Owner | Why |
|---|---|---|
| UART | core0 | one USB-UART line; core1 logs through a mailbox ring |
| SPI1 (JB) + I2C (JB): SD card, DAC | core0 | used together, same Pmod |
| SPI (JA) + JA-GPIO: ST7789 display | core1 | drawing is a natural core1 job |
| LED | shared | through new SET/CLR/XOR registers |
| 7-segment | one owner | a single register of raw segment bytes |
| switches, buttons | read by both, IRQ routed to one | inputs have no side effects on read |

`gpio_out` (LEDs and the JA display pins) gains `OUT_SET`, `OUT_CLR` and
`OUT_XOR` aliases, so changing some bits is one bus write and two cores cannot
overwrite each other's bits in a read-modify-write.

## Interrupts (per core)

| IRQ | Source |
|---|---|
| 0 | the core's own timer |
| 1, 2 | the core's own ebreak/illegal instruction, misaligned/bus error |
| 3 | switch, if routed to this core (`IRQ_ROUTE` bits 1:0, `{core1, core0}`) |
| 4 | button, if routed to this core (`IRQ_ROUTE` bits 3:2) |
| 5 | the core's own BUSFAULT |
| 6 | IPC: my RX FIFO not empty |
| 7 | IPC: doorbell |
| 8..31 | free |

A route selects the cores that see the source's level: one core, both, or none (the
reset default is core 0 for both). With both selected each sees the same level, and
whichever clears the source's `PEND` ends it for both, so sharing an interrupt is by
agreement in software. The routes freeze with the ownership table.

## What core1 can and cannot do to core0

- **Cannot:** reset or stop core0, reach core0's RAM, heap, cache or stack,
  change the access mask after it is locked, raise core0's fault interrupts.
- **Can (on purpose):** write the mailbox RAM, fill core0's RX FIFO, ring the
  doorbell, hold a lock, use the peripherals it was given, and slow core0's
  cache misses by missing a lot itself.
- picorv32 has no privilege levels, so this is a **bug catcher, not a security
  boundary**: core1's code could misuse what is shared with it. A lock that is
  never released is diagnosed through `LOCK_OWNER` and the timeouts of the
  waiting calls.

## Software

- New `fw/sdk/hal/ipc/ipc.h`: the two API layers above and
  `ipc_setup(owners, n, core1_main)`.
- Linker script: RAM 32 KB and heap 32 KB per core, the `.shared` and
  `.shared_bss` sections at `0x60000000`; core0's `Reset_Handler` gains their copy
  and zero loops.
- A core1 startup (`core1_entry`, in `startup.S`): stack and `gp`, copy
  the IRQ header and `.data` from flash into core1's own RAM, zero `.bss`, call the
  function `ipc_core1_fn` holds. It is the existing `Reset_Handler` with a
  different last call, and without the `.shared`/`.shared_bss` loops or
  `SystemInit()`; it is linked only by a program that calls `core1_start`.
- Rules: no waiting call, `malloc` or sleeping (`__WFI`) inside an interrupt
  handler -- only the non-blocking ones (`sem_post`, `mutex_try_lock`,
  `queue_try_push/try_pop`, `msg_*`, `ring_put`, `ipc_log`); stdio on core0
  only, core1 logs through `ipc_log()`; check `fifo_can_send()` before
  `fifo_send`; never touch a pool block after sending it; take several locks
  always in the same order; do not arm or unmask the timer across a waiting
  call (the layer's timeout alarm owns it for the duration, see
  [User API](#user-api)).

## BRAM budget

| Memory | Blocks |
|---|---|
| 2 × private RAM 32 KB | 16 |
| 2 × private heap 32 KB | 16 |
| 2 × flash cache 8 KB | 4 |
| mailbox RAM 8 KB | 2 |
| **total** | **38 / 50** (12 spare) |

(The 8 KB boot ROM would add 2 blocks if inferred as block RAM; it holds a
~40-word image now, and yosys keeps it in distributed logic.)

The single core used 36 blocks (RAM 64 KB, heap 64 KB). The sizes are tile
parameters (`CORE0_*`/`CORE1_*_BITS` in `rtl/soc.v`). Measured on every
example: at most ~10.5 KB of RAM (slideshow) and ~1.2 KB of heap (the `heap`
example; no other example calls `malloc`). Step 1 shrank the heap to 16 KB and
kept the RAM at 64 KB (48 blocks, which is what steps 1 to 5 built). The sizes
are now 32 KB + 32 KB per tile (38 blocks, `RAMB36E1` 38 in
`build/oss/pnr.log`): the RAM is still about three times the largest need,
the heap keeps being its own region so that a runaway allocator hits its own
fault and never `.data`/`.bss`/the stack, and the eight freed blocks are
headroom. `STACKADDR` is `0x20008000`. Both tiles get the same sizes: one firmware image
and one linker script serve both cores, so anything that fits core0's RAM must
fit core1's.

## Verification

- **Regression:** every `make sim*` target prints `RESULT: PASS` (the twelve
  unit and SoC testbenches), `python3 tools/isp.py --selftest` passes, `make
  firmware` builds, and `make ossbit` builds with `RAMB36E1` 40 and Fmax above
  the 55 MHz floor (69.9 MHz after step 5).
- **`tb_ipc`:** the IPC block and the shared-slave arbiters against two
  bus-functional masters: lock mutual exclusion under contention, FIFO
  empty/full/overflow flags and levels, IRQ levels, doorbell set/clear, the
  core0-only rule, the GPIO aliases.
- **`simdual` (the real SoC, five images):** `dualcore` (the start-up rules,
  the mailbox RAM, the boot ROM's two ports), `dualcore_stop` (stopping core1
  mid-transfer), `dualcore_own` (peripheral ownership, interrupt routing, the
  aliases) and, since step 5, `dualcore_sync` (the upper API layer): both
  cores increment one mutex-protected counter 10,000 times each from their
  main loops and the testbench reads exactly 20,000 out of the mailbox RAM --
  the increment is a read-modify-write, so any run where both cores held the
  mutex at once comes up short. The same image covers the semaphore and queue
  fed from core1's timer interrupt, the message pool (exhaustion, the
  empty-FIFO `msg_recv() == NULL`, a three-block transfer both ways checked)
  and the log ring (512 known characters through it while core0 drains,
  then `ipc_log_drain()`). The counter check was mutation-checked: with the
  mutex's internal lock skipped, it comes out at 77 instead of 20,000.
  The fifth, `dualcore_dma` (`+MODE=4`), tests the DMA engine itself on both
  cores: memory to memory with the finish interrupt, a chain, 1 KB to the display
  wire while the CPU hammers the same mailbox RAM, an SD block received from
  SPI1, and one access refused for each core. The testbench counts what only the
  wires show (the 1024 display bytes, the engine's two refusals, the card's
  commands); three SoC-level mutations are caught (ownership check off, interrupt
  to the wrong core, `arb3`'s transaction lock off).
  Writing it turned up a bug in the upper layer, fixed in the same change: the
  waiting calls documented that they let the doorbell's reserved bit through
  (`DB_IE`, per core and 0 after reset) but never did, so a sleeper was only
  ever woken by its timeout alarm -- right answers, a whole timeout late, and
  invisible to `dualcore_sync`, whose waits all end well inside a long timeout
  after the first alarm has left the timer's pending bit set (every later
  `waitirq` then returns at once, so the later waits poll). `ipc_sleep_until()`
  now sets the bit, and `dualcore_sync` has a phase A0 that waits for a mutex
  on the program's FIRST sleep, with an upper bound on the wait: without the
  fix it fails (the wait lasts about the 200 ms timeout), with it the wait
  ends about 4 ms in, when core 1 unlocks.
- **Access mask:** a forbidden access must return 0, drop the write and record
  the address and kind in the right core's BUSFAULT; writes after the lock bit
  must have no effect.
- **On the board:** `dualcore`, `dualcore_sync` and, at the time, the two-core
  slideshow `dualslide` (core0 reads the SD card, core1 draws; since removed, its
  measurements below stay as the record of the optimisation path) run (see "Open
  items and risks"); per-core cache hit/miss counters, to see what the private caches
  cost, are still open.

## Implementation order

The detailed, authoritative order is the [implementation plan](dual-core-plan.md);
in short:

0. Split `soc.v` into a tile module and an uncore, still one core. No behaviour
   change; full regression.
1. Second tile with private memories only, core1 held in reset; the flash miss
   arbiter.
2. Shared-slave arbiters and the IPC block: `CORE_ID`, hardware locks, FIFOs,
   doorbell, run/entry, the `IRQ_ROUTE`/`ACCESS` registers.
3. Mailbox RAM, dual-port boot ROM with the core1 stub, `ipc.h`, the `.shared`
   section, core1 startup.
4. The access mask and IRQ routing enforced, the `gpio_out` SET/CLR/XOR aliases.
5. Upper API layer and documentation; then board measurements.

## Open items and risks

Steps 0-5 ran in simulation and in the open-source bitstream flow; step 6, the
board, has been started and is **partly done**.

- **Verified on a Basys 3** (the 40-RAMB36 bitstream, written to the flash with
  `make ossflash` and configured from it after a power cycle; each program
  uploaded with `tools/isp.py` through the unchanged bootloader on core 0):
  `blink`, `seg7`, `switches`, `muldiv` (all 28 result words equal the host's
  expected values), `heap` (the 32 KB heap: list, `malloc`, the oversized
  `malloc` returning NULL) and `st7789` (a 240x240 display on Pmod JA, SPI at
  25 MHz plus the DC/RST pins of the rewritten `gpio_out` block: the frame
  counter climbs) and `slideshow` (an SD card on Pmod JB through `SPI1` and
  FatFs, ten `imgN.raw` frames streamed with multi-block reads to the display
  on Pmod JA, shown with the right colours), and the two-core images `dualcore` and
  `dualcore_sync`, which both reported `0x600D` on the LEDs (`dualcore_sync`
  before the doorbell-wake fix described under "Verification": its image has
  changed since and is to be re-run on the board) -- every check
  passed, including core 1's start-up through the boot ROM stub, private versus
  shared memories, the access mask refusing core 1's LED accesses, both ROM
  ports read at once, a restart of core 1, and the mutex-protected counter
  reaching exactly 20,000 from both cores, plus the semaphore, queue, message
  pool and log ring.
- **`dualslide` on the board** (removed since; kept as the record of the optimisation path. The two-core slideshow: core 0 owns the UART and
  the SD card on Pmod JB, core 1 owns the display on Pmod JA, three 1 KB shared
  buffers handed over through two queues): the images appeared on the display,
  and a 45 s UART capture holds 21 frames -- the ten images twice, then
  `IMG1` -- each one 158 ms (three of them 161-163 ms), with no error line from
  either core. This is the first board run where both cores do real, concurrent
  I/O work. The single-core `slideshow` (the version of that time, since rewritten, see the
  end of this list) now prints the same per-frame line (read
  plus draw, `f_open` and the pause left out, the same interval `dualslide`
  times): **253 ms** on all 17 frames of a 40 s capture, against 158 ms, so the
  two-core pipeline is 1.60 times faster (95 ms, 37.5 % less per frame; 4.0 to
  6.3 frames a second). Each side of the pipeline therefore takes between 95 and
  158 ms of a frame (the two add up to 253 ms, and neither can exceed the
  overlapped 158), a fairly balanced split: a perfect overlap of two equal stages
  would reach 2x. The `dualslide_prof` image (the same program with per-side
  cycle counters, `DUALSLIDE_PROFILE`) takes the two sides apart. Per frame
  (158 ms), identical on 10 of 11 frames: **core 0 spends 155.1 ms in `f_read`**
  (the SD card) and only 1.2 ms waiting for a free buffer, 0.9 ms for the frame to
  end and 1.3 ms handing chunks over; **core 1 draws for 127.1 ms and waits
  29.2 ms for data** (113 chunks). So the **SD side limits the pipeline** and the
  display idles for a fifth of every frame. Two measurements fix the split of the
  SD side (the single-core 253 ms less the 127.1 ms draw leaves 125.9 ms for its
  reads, in 8 KB chunks, against 155.1 ms here in 1 KB chunks): the byte loop
  costs about 121 ms (53 cycles a byte, the same class as the display's 55) and
  **every `f_read` call adds about 0.3 ms** (about 15,000 cycles: `CMD18`, the
  response and busy waits, `CMD12`, FatFs), so the 113 small reads cost about
  34 ms of the SD side's 155. The display loop's 55 cycles a byte were also
  measured in simulation: 16 cycles of wire time at the 25 MHz SCK and about 39
  cycles of CPU and bus (seven instructions, one of them a read-back of the SPI
  data register that nothing uses), added, not overlapped, because the SPI data
  write blocks the core until the byte has shifted out. **Not measured:** the
  start-up lines (banner, `f_mount`), which the capture missed. The program ran
  with the doorbell-wake fix described above.

  A firmware-only change then cut the per-byte overhead of both loops (commit
  `fa066a7`, no RTL: the display loop drops the read-back of the SPI data
  register that nothing used, and both loops handle four bytes per turn). The
  display loop went from 183 to about 162 clocks a byte in simulation (39 to
  about 18 of overhead). On the board the same profile now reads: **132 ms per
  frame** (7.6 frames a second, 1.92 times the single-core 253 ms and 1.20 times
  the earlier 158 ms), core 0 `f_read` 128.9 ms, core 1 `draw` 78.4 ms and
  waiting 51.4 ms for data, and the images are unchanged. Both numbers had been
  predicted from a model of the loops (about 78 and 130 ms); a second prediction
  for the SD loop, made from a rougher count, said 146-148 ms and was wrong, so
  the model is the one to trust. The SD side is therefore still the limit, and
  113 reads of 1 KB still cost about 34 ms of its 129 in per-read overhead.

  The next change removed that overhead (commit `c9f80df`, firmware only): the
  SD driver keeps the multi-block read (`CMD18`) open between calls when the
  next request continues where the last ended, so the card is restarted once per
  sequential run instead of once per `f_read`; any other request closes it
  (`CMD12`), and `sdspi_stream_end()` closes it when a program stops reading. The
  protocol is tested on the host against a software SD card in SPI mode (`make
  simsd`, 339 checks, mutation-checked), since the RTL simulation has no SD
  model. On the board: **97 ms per frame** (10.3 frames a second, 2.6 times the
  single-core 253 ms), `f_read` 94.2 ms, `draw` 78.5 ms, core 1 waiting 16.8 ms,
  images unchanged. The `f_read` time fell by 34.7 ms, all of the per-read
  overhead: it was the card's restart latency, not FatFs' CPU time (a rougher
  estimate had expected 110-115 ms and was wrong). The SD side still limits by
  16 ms, its byte loop being CPU-bound; going further needs hardware.

  That hardware was a FIFO/burst path in the SPI masters (commit `7851a56`,
  fixed in `4056838`): two 32-byte FIFOs and three registers per block, so the
  CPU queues four display bytes in one store (`TXW`) or has a block clocked in
  with one write (`RXN`) and pops it four bytes at a time (`RXW`), and the
  wire runs at its floor of 16 clocks a byte instead of waiting for the CPU
  between bytes. On the board: **48 ms per frame** (20.8 frames a second, 5.3
  times the single-core 253 ms), `read` 42.2 ms, `draw` 45.3 ms, core 0 waiting
  4.0 ms for a free buffer, core 1 1.5 ms for data; the single-core `slideshow`
  went from 253 to 85 ms. The wire floor is 36.9 ms for each side (115,200
  bytes at 16 clocks), so `draw` was 8.4 ms and `read` 5.3 ms above it. The
  display's share was the CPU, not the wire: `st7789_send_data` built every word
  from four byte loads and three shifts -- the core has no barrel shifter, so a
  shift by 24 takes about 14 clocks -- roughly 80-90 clocks a word against the
  wire's 64. The image buffers are word-aligned, so a plain `lw` does it (a
  little-endian `lw` puts the lowest address in `[7:0]`, the byte `TXW` sends
  first, so the value is the same), and the hot loop became four instructions
  (`lw`, `addi`, `sw`, `bne`). Measured: **45 ms per frame** (22.2 frames a
  second, 5.6 times the single-core 253 ms), `draw` 37.4 ms (0.5 ms above the
  wire), core 1 now waiting 6.0 ms for data and `read` 42.2 ms the limit,
  images unchanged. A pointer that is not word-aligned keeps the byte loop.

  The last step was the DMA engine ([DMA engine](dma-design.md)): the display's
  chunks and the SD blocks, both in the mailbox RAM, are moved by channels instead
  of by the CPU. **The frame stays 45 ms** (the SD side limits it), but core 1 is
  in the display driver 37.6 ms a frame of which only about 1.9 ms is its own
  work, and core 0's `f_read` (42.7 ms) waits 36.8 ms for the block's channel.
  That wait was a poll when this was measured; it is a sleep in `waitirq` now (see [DMA engine](dma-design.md#waiting-for-a-channel)).
  A last variant skips RAM altogether: on **one core**, each 512-byte block goes
  from the card to the display by a channel ([DMA engine](dma-design.md#the-card-straight-to-the-display)),
  **39 ms a frame**, faster than the two-core 45 ms because reading and drawing are
  one pass and the per-chunk hand-offs are gone.
  The first board run of the burst path's other end exposed a second bug the
  simulations had hidden: with CPHA=1 the seamless reload moved MOSI on the
  edge the display latches on, which the display showed as colour distortion (see
  [Peripherals](peripherals.md#spi-master-pmod-ja)); fixed, the colours are right.

  The first board run did not work, and the way it failed is worth keeping:
  every SD block read hung, at a different word on each run (64, 96), with the
  engine idle, `RXN` at 0 and a byte or two still in the FIFO. The cause was
  that `RXN` had no backpressure. The CPU runs from flash through a cache whose
  miss costs a few hundred clocks, the engine clocks a byte every 16, and the
  FIFO holds 32, so a CPU that stalls once falls behind by more than the FIFO
  holds; the engine dropped the bytes that did not fit, still counted `RXN`
  down, and `RXW` then waited for bytes that no longer existed. A second bug
  sat behind it, `RXW` returning its first byte in `[31:24]` instead of
  `[7:0]`, which would have byte-swapped every word. Neither showed in
  simulation because the testbench consumer never paused, and the display-side
  test only exercises `TXW`. What the debugging showed besides: UART prints
  inside the read loop starve the FIFO themselves (a print costs ~87 us a
  byte against 16 clocks), so a trace there changes the failure it is chasing;
  the LEDs, one store, did not. The fix, and tests that fail without it, are
  described in [Verification status](verification.md).
- **The two-core test images on the board** (LED verdict 0x600D): `dualcore`,
  `dualcore_stop` (core 1 stopped in the middle of an SPI byte), `dualcore_sync`
  (the mutex/semaphore/queue layer, re-run after the doorbell-wake fix, so the
  sleeping-wait phase now has a board result), `dualcore_own` (peripheral ownership,
  refused accesses, the `ACCESS` lock; the interrupt-routing step needs switch 0 and
  btnU pressed, so the image waits a minute for them -- with the simulation's 20 ms
  it showed check 7 failed, a test-design limit, not hardware) and `dualcore_dma`
  (the DMA engine on both cores: copy, chain, interrupt routing to the starting
  core, a refused access for each core, 1 KB to the display while the CPU hammers
  the same mailbox RAM, an SD block compared with the CPU's own read of it).
- **Not verified on the board:** `audio_dac` (the I2C DAC was not attached); per-core cache hit/miss counters (not
  implemented); behaviour over a long run or across temperature; the UART
  output of `dualcore_sync`'s final log drain and of `slideshow`'s start-up
  lines (only the LED verdicts and what the display showed were observed).
- **Quad SPI reads:** the flash caps the plain `0x03` opcode at 40 MHz and the
  50 MHz system clock keeps SCK at 25 MHz; enabling `spimemio`'s quad mode
  needs firmware that sets the flash's own Quad-Enable bit first (out of
  scope, see the README). The miss arbiter in front of `spimemio` is
  mode-agnostic.
- **Timing:** Fmax went from 87 MHz (step 1) to 66 MHz (step 2), 63.2 MHz
  (step 3: the mailbox RAM, the second ROM port and the stop handshake),
  65.5 MHz (step 4: the access-mask enforcement) and 69.9 MHz after step 5
  (no RTL change; placement variance). Still above the 55 MHz floor the plan
  sets; the critical path is a tile's address through the IPC arbiter's
  combinational grant into the IPC block's state. If a later step eats the
  margin, the IPC block can register its request (one wait state per IPC
  access) to cut that path.
- **The upper layer's timeout alarm** is built on the core's own one-shot
  timer: its pending bit is latched and software cannot clear it, so after a
  timeout the layer's waits poll instead of sleeping until the program takes
  an interrupt of its own (see [User API](#user-api)). A future picorv32
  change with a clearable pending register would remove that trade.

Resolved along the way: memory sizes (step 1: RAM 64 KB and heap 16 KB per
core; now RAM 32 KB and heap 32 KB, [BRAM budget](#bram-budget)); the `soc.v` split (step 0, done first and
on its own); the dual-port boot ROM (step 3: yosys maps the two read ports
onto the same two RAMB36E1 in true dual-port mode, the same 2 blocks as the
single-port ROM, and `make simdual` checks every read through both ports
against the array, including cycles where both cores read at once); LUT use
(7,489, 36 %, after step 1; 8,747 after step 2; 8,773 after step 3 -- the IPC
block about 610 LUTs, the twelve shared-slave arbiters about 650; one arbiter
for the whole uncore would save about 250 LUTs but measured 57 MHz instead of
66, since its grant then steers a full 32-bit address into every slave's
decode). A peer RAM window at `0x50000000` was in the first draft and was
never built: nothing needed it.

## Where these ideas come from

None of the mechanisms is new; this table lists where each one appears in
production microcontrollers (from memory, not checked against datasheets):

| Here | Similar to |
|---|---|
| hardware locks, read = acquire | RP2040 SIO spinlocks (a core without atomics, like picorv32) |
| `mutex`/`semaphore`/`queue` on top of the locks, numbers reserved for the SDK | RP2040 SDK (`mutex_t`, `semaphore_t`, `queue_t`, reserved spinlock IDs) |
| two FIFOs with IRQ | RP2040 SIO FIFOs (8 deep there), NXP Messaging Unit |
| doorbell as the wake-up | the inter-processor interrupt an OS uses inside its semaphores |
| core1 held, started by core0 with an entry address | RP2040, nRF5340 |
| private fast memory per core | AURIX scratchpads |
| per-peripheral access mask | NXP XRDC/RDC, AURIX ACCEN, nRF5340 SPU |
| IRQ routing | ESP32 interrupt matrix, RP2040 per-core interrupt enables |
| GPIO SET/CLR/XOR | RP2040 SIO GPIO |
| core1 prints through core0 | OpenAMP / RPMsg virtual UART |
