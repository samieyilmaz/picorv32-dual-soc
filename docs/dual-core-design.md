# Dual-core design (proposal)

**Status: design proposal, nothing here is implemented.** It records the
decisions reached so far for turning the single-core SoC into two cores that
can communicate, so they can be reviewed before any RTL is written. Offsets
and bit numbers are a draft.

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
 │               ├─► private heap  16 KB           │   │               ├─► private heap  16 KB           │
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
| Flash | **read-only at run time**; only the bootloader writes it, on core0, while core1 is held |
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
| `0x30000000` | 16 KB | heap | **private** |
| `0x40000000`–`0x40023FFF` | | peripherals, as today | shared, access mask |
| `0x40030000` | 4 KB | IPC block | shared |
| `0x50000000` | 32 KB | peer RAM window (optional, debug/load only) | other tile's RAM |
| `0x60000000` | 8 KB | mailbox RAM | shared |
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
  ├─ core0: boot ROM 0x1FFF0000 → bootloader (unchanged, 2 s ISP window)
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

- core0's reset vector is `0x1FFF0000` (the bootloader, as today); core1's is a
  small stub elsewhere in the same boot ROM. Both are fixed parameters.
- If `ipc_setup` is never called, core1 stays in reset forever and the system is
  today's single-core SoC.
- core0 can put core1 back into reset by writing `CORE1_RUN ← 0`.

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
- **Only writer:** the bootloader, bit-banging through `SPICFG`, on core0, while
  core1 is held in reset and its cache is empty. An optional interlock rejects
  `SPICFG` writes unless core1 is in reset.
- Cost of private caches: hot lines of shared code sit in both caches, and both
  cores fetch at start-up. Enabling quad SPI later would shorten every miss for
  both.

## Heap and shared data

- `malloc` uses each core's private heap; `__malloc_lock` stays empty.
- The mailbox RAM holds two kinds of things:
  1. **lock-free single-producer/single-consumer rings** (for example core1's log
     ring that core0 drains to the UART);
  2. a **message pool** of fixed 64-byte blocks (about 112 blocks after a 1 KB
     control area), whose free list is protected by an SDK-reserved lock.

```
sender                                   receiver (IRQ 6 handler)
  m = msg_alloc()     lock, pop free       while ((m = msg_recv()) != NULL) {
  fill *m             mailbox RAM              handle(m)
  msg_send(m)   ───── FIFO + IRQ 6 ────►       msg_free(m)    lock, push free
                                           }
```

A block belongs to exactly one core at a time: the sender gives it up at
`msg_send`, the receiver owns it until `msg_free`. Its contents therefore need
no lock; only the free list does.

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
- Structures that need more than zero or a constant (the message pool's free
  list, ring indices) are built by `ipc_setup`, still before core1 starts.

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

Two layers. Everything is in the new `fw/sdk/hal/ipc.h`.

**Upper layer, recommended:** objects live in shared memory; their internal
state is protected by one SDK-reserved lock, so their number is not limited by
the 16 hardware locks.

| Object | Calls | Waiting |
|---|---|---|
| `mutex_t` | `mutex_lock(m, timeout)`, `mutex_try_lock(m)`, `mutex_unlock(m)` | sleeps (`__WFI`), woken by the SDK doorbell bit |
| `semaphore_t` (counting) | `sem_wait(s, timeout)`, `sem_try_wait(s)`, `sem_post(s)` | same |
| `queue_t` (fixed-size items) | `queue_push/pop(q, item, timeout)`, `queue_try_push/try_pop` | same |
| message pool | `msg_alloc()`, `msg_send(m)`, `msg_recv()`, `msg_free(m)` | non-blocking |

- While an SDK call holds its internal lock it masks its own core's interrupts,
  so an interrupt handler on the same core can never wait for a lock that the
  code it interrupted is holding.
- Usable inside an interrupt handler: only calls that never wait (`sem_post`,
  `mutex_try_lock`, `queue_try_push/pop`, `msg_*`). `mutex_lock`, `sem_wait` and
  the waiting queue calls are not, since a handler cannot sleep.
- `mutex_t` has an owner: unlocking from the other core is an error, and locking
  it twice from the same core is an error (not recursive).
- Every waiting call has a timeout and reports when it expires; `mutex_owner()`
  and contention counters help diagnose.
- These objects coordinate the **two cores**. There are no threads within a core,
  so protecting data between a core's main loop and its own interrupt handler is
  done by masking that interrupt.

**Lower layer, advanced:** thin wrappers over the IPC registers, for users who
want deterministic timing and no overhead: `core_id()`, `lock_try(n)`,
`lock_release(n)`, `lock_claim_unused()`, `fifo_send(w)`, `fifo_recv()`,
`fifo_can_send()`, `db_ring(mask)`, `db_pending()`, `db_clear(mask)`. The register
structure is also in `picorv_soc.h`, like every other peripheral.

Numbers reserved so the two layers cannot collide:

| Resource | Reserved for the SDK | Free for the user |
|---|---|---|
| hardware locks | `LOCK[0..3]` (sync objects, message pool) | `LOCK[4..15]`, via `lock_claim_unused()` |
| doorbell bits | bit 0 (`EV_SYNC`, wakes waiters) | bits 1..31 |

The FIFO is not reserved: it carries any 32-bit word, from a single value or a
command (for example `type << 24 | value`) to the number of a message-pool block.
Messages of several words need a header and must be sent from one context (or
with interrupts masked) so a handler's words cannot land in the middle; the
receiver waits until the whole message is there.

### Examples

Start-up (core0):

```c
static const io_owner_t owners[] = {
    { DEV_UART, CORE0 }, { DEV_SPI1, CORE0 }, { DEV_I2C, CORE0 },
    { DEV_SPI0, CORE1 }, { DEV_JA_GPIO, CORE1 },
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

Base `0x40030000`. Every register is reached through the IPC arbiter.

| Offset | Register | Access | Function |
|---|---|---|---|
| `0x000` | `CORE_ID` | RO | 0 or 1, the reading core |
| `0x100 + 4n` | `LOCK[n]`, n = 0..15 | read / write | read: 1 = acquired now, 0 = held by another; write: release |
| `0x140` | `LOCK_STATUS` | RO | bit n = lock n held |
| `0x144` | `LOCK_OWNER` | RO | bit n = owner of lock n (0/1), valid when held |
| `0x148` | `LOCK_ERR` | W1C | bit n = released by a core that did not hold it |
| `0x200` | `FIFO_ST` | RO, W1C | see below |
| `0x204` | `FIFO_WR` | WO | push one word to the **other** core's RX FIFO |
| `0x208` | `FIFO_RD` | RO | pop one word from **my** RX FIFO |
| `0x20C` | `FIFO_IE` | RW | bit 0: IRQ 6 enable |
| `0x300` | `DB_SET` | WO | OR the written mask into the **other** core's `DB_PEND` |
| `0x304` | `DB_PEND` | RO, W1C | my pending doorbell bits |
| `0x308` | `DB_IE` | RW | doorbell IRQ mask; IRQ 7 = `|(DB_PEND & DB_IE)` |
| `0x400` | `CORE1_ENTRY` | RW, core0 only | core1's start address |
| `0x404` | `CORE1_RUN` | RW, core0 only | bit 0: 1 = core1 released |
| `0x408` | `C1_STATUS` | RO | bit 0 `started`, set by the core1 stub |
| `0x500` | `IRQ_ROUTE` | RW | per routed IRQ, 2 bits {core1, core0}: bits 1:0 switch, 3:2 button |
| `0x600` | `ACCESS[d]` | RW until locked | per peripheral d, 2 bits {core1, core0}: who may access it |
| `0x680` | `ACCESS_LOCK` | write 1, sticky | freezes `ACCESS` and `IRQ_ROUTE` until reset |

`FIFO_ST` bits: 0 `RX_VLD` (my RX holds data), 1 `TX_RDY` (the other RX is not
full), 2 `TX_OVF` (pushed while full, sticky), 3 `RX_UDF` (popped while empty,
sticky), 13:8 `RX_LVL` (0..32). The FIFOs are 2 × 32 × 32 bits of LUT RAM: the
natural depth of 7-series distributed RAM, so 32 entries cost about the same
logic as 8 (an estimate, to be confirmed in synthesis).

Writes by core1 to the core0-only registers are ignored and recorded in core1's
BUSFAULT.

## Peripherals

**Default after reset: every peripheral is accessible to core0 only.** An
application that uses core1 hands peripherals to it in `ipc_setup`, before core1
starts, then locks the assignment. An access by a core the mask does not allow
is acknowledged like an unmapped access (reads return 0, writes are dropped)
and recorded in that core's BUSFAULT.

Suggested assignment for a two-core application:

| Peripheral | Owner | Why |
|---|---|---|
| UART | core0 | one USB-UART line; core1 logs through a mailbox ring |
| SPI1 (JB) + I2C (JB): SD card, DAC | core0 | used together, same Pmod |
| SPI (JA) + JA-GPIO: ST7789 display | core1 | drawing is a natural core1 job |
| LED | shared | through new SET/CLR/XOR registers |
| 7-segment | one owner | a single value register |
| switches, buttons | read by both, IRQ routed to one | inputs have no side effects on read |

`gpio_out` (LEDs and the JA display pins) gains `OUT_SET`, `OUT_CLR` and
`OUT_XOR` aliases, so changing some bits is one bus write and two cores cannot
overwrite each other's bits in a read-modify-write.

## Interrupts (per core)

| IRQ | Source |
|---|---|
| 0 | the core's own timer |
| 1, 2 | the core's own ebreak/illegal instruction, misaligned/bus error |
| 3 | switch, if routed to this core |
| 4 | button, if routed to this core |
| 5 | the core's own BUSFAULT |
| 6 | IPC: my RX FIFO not empty |
| 7 | IPC: doorbell |
| 8..31 | free |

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

- New `fw/sdk/hal/ipc.h`: the two API layers above and
  `ipc_setup(owners, n, core1_main)`.
- Linker script: RAM 32 KB and heap 16 KB per core, the `.shared` and
  `.shared_bss` sections at `0x60000000`; core0's `Reset_Handler` gains their copy
  and zero loops.
- A core1 startup (`core1_entry`): stack and `gp`, copy the IRQ header and
  `.data` from flash into core1's own RAM, zero `.bss`, call `core1_main`. It is
  the existing `Reset_Handler` with a different last call.
- Rules: no waiting call or `malloc` inside an interrupt handler; stdio on core0
  only; check `fifo_can_send()` before `fifo_send`; never touch a pool block after
  sending it; take several locks always in the same order.

## BRAM budget

| Memory | Blocks |
|---|---|
| 2 × private RAM 32 KB | 16 |
| 2 × private heap 16 KB | 8 |
| 2 × flash cache 8 KB | 4 |
| boot ROM 8 KB | 2 |
| mailbox RAM 8 KB | 2 |
| **total** | **32 / 50** |

Today's single core uses 36 blocks (RAM 64 KB, heap 64 KB). The sizes are tile
parameters: 18 spare blocks allow, for example, 48 KB of RAM per core (40 / 50).

## Verification plan

- **Step 0 regression:** after splitting `soc.v` into tile + uncore with one
  core, all eight existing `make sim*` targets must still pass, and `make
  ossbit` must still build.
- **`tb_ipc`:** both cores increment one lock-protected counter 10,000
  times each; the result must be exactly 20,000. FIFO empty/full/overflow flags
  and IRQ levels; doorbell set/clear; core1 start handshake; message-pool
  alloc/free races with no lost blocks.
- **Access mask:** a forbidden access must return 0, drop the write and record
  the address and kind in the right core's BUSFAULT; writes after the lock bit
  must have no effect.
- **On the board:** a two-core slideshow (core0 reads the SD card, core1 draws),
  with per-core cache hit/miss counters to see what the private caches cost.

## Implementation order

0. Split `soc.v` into a tile module and an uncore, still one core. No behaviour
   change; full regression.
1. Second tile with private memories only; core1 held in reset.
2. IPC block: `CORE_ID`, hardware locks, FIFOs, doorbell, run/entry, IRQ routing.
3. Mailbox RAM, dual-port boot ROM with the core1 stub, `ipc.h`, the `.shared`
   section, core1 startup.
4. Shared-slave arbiters, the flash miss arbiter, the access mask, the
   `gpio_out` SET/CLR/XOR aliases.
5. Board measurements.

## Open items and risks

- **Memory sizes.** Shrinking today's 64 KB RAM and 64 KB heap to 32 KB and 16 KB
  must be checked against the existing examples (`heap`, `slideshow`,
  `audio_dac` use the heap). If they do not fit, core0 can be given larger
  memories by parameter; capability stays symmetric.
- **Logic and timing:** LUT use is estimated to rise from about 20 % to 35–40 %;
  not measured. The arbiters lengthen the address path; 50 MHz is expected to be
  comfortable (90 MHz today) but this must be confirmed.
- **The `soc.v` split** is the riskiest step and is done first, on its own.
- **Dual-port boot ROM** inference in the open-source flow (yosys + nextpnr) is
  untested; if it does not infer, the ROM gets a 2:1 arbiter like the other
  shared slaves.

## Where these ideas come from

None of the mechanisms is new; this table lists where each one appears in
production microcontrollers (from memory, not checked against datasheets):

| Here | Similar to |
|---|---|
| hardware locks, read = acquire | RP2040 SIO spinlocks (a core without atomics, like picorv32), STM32H7 HSEM |
| `mutex`/`semaphore`/`queue` on top of the locks, numbers reserved for the SDK | RP2040 SDK (`mutex_t`, `semaphore_t`, `queue_t`, reserved spinlock IDs) |
| two FIFOs with IRQ | RP2040 SIO FIFOs (8 deep there), NXP Messaging Unit, STM32 IPCC |
| doorbell as the wake-up | the inter-processor interrupt an OS uses inside its semaphores |
| core1 held, started by core0 with an entry address | RP2040, STM32H7, nRF5340 |
| private fast memory per core | STM32H7 TCM, AURIX scratchpads |
| per-peripheral access mask | NXP XRDC/RDC, AURIX ACCEN, nRF5340 SPU |
| IRQ routing | ESP32 interrupt matrix, RP2040 per-core NVIC |
| GPIO SET/CLR/XOR | RP2040 SIO GPIO, STM32 BSRR |
| core1 prints through core0 | OpenAMP / RPMsg virtual UART |
