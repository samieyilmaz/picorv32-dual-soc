/* Core access layer for the PicoRV32 CPU. It knows the core (its custom IRQ
 * instructions, the 32-line IRQ mask, the built-in one-shot timer) but
 * nothing about the SoC around it. Do not include it directly: include the
 * device header (picorv_soc.h), which defines IRQn_Type first and then
 * pulls this in.
 *
 * The custom instructions (getq, setq, retirq, maskirq, waitirq, timer) all
 * live in the CUSTOM0 opcode (0x0b) with funct3 = 0; the funct7 field
 * selects the operation. Plain -march=rv32i binutils has no mnemonics for
 * them, so every use must be spelled out as a GNU as `.insn r` directive --
 * through the macros below in .S files, and through the inline asm
 * intrinsics in C.
 *
 * The encodings mirror the decoder in rtl/vendor/picorv32.v; a wrong
 * funct7 still assembles cleanly, just into a different custom op, so
 * keep this file in sync with the RTL. Note that retirq ignores the
 * assembled rs1 (hardware forces q0), and that in getq/setq the q
 * register index (0..3) rides in the rs1/rd field respectively.
 */

#ifndef CORE_PICORV32_H
#define CORE_PICORV32_H

#ifndef __ASSEMBLER__

#include <stdint.h>

/* ---- intrinsics ---------------------------------------------------------- */

/* rd = old mask; mask = rs1.  A SET bit masks the line. */
static inline uint32_t __picorv32_maskirq(uint32_t mask)
{
    uint32_t old;
    __asm__ volatile (".insn r 0x0b, 0, 0x03, %0, %1, x0"
                      : "=r"(old) : "r"(mask));
    return old;
}

/* rd = old timer; timer = rs1 */
static inline uint32_t __picorv32_timer(uint32_t cycles)
{
    uint32_t old;
    __asm__ volatile (".insn r 0x0b, 0, 0x05, %0, %1, x0"
                      : "=r"(old) : "r"(cycles));
    return old;
}

/* rd = pending irq mask */
static inline uint32_t __picorv32_waitirq(void)
{
    uint32_t pending;
    __asm__ volatile (".insn r 0x0b, 0, 0x04, %0, x0, x0"
                      : "=r"(pending));
    return pending;
}

/* rd = cycle counter. This is the plain (non-custom) RISC-V "rdcycle"
 * pseudo-instruction -- csrrs rd, 0xC00, x0 -- which plain rv32i binutils
 * has no mnemonic for either, since picorv32 implements no standard CSRs
 * except this one counter (ENABLE_COUNTERS=1, rtl/vendor/picorv32.v:1079):
 * opcode SYSTEM (0x73), funct3 CSRRS (2), rs1 = x0, csr = 0xC00. The CSR
 * address rides in the .insn i immediate field, which packs it as a signed
 * 12-bit value -- 0xC00 two's-complement is -1024, not 0xC00 itself. Used
 * by fw/boot/boot.c for the host wait window and its timeouts; not needed
 * anywhere else, hence no assembler-macro counterpart. */
static inline uint32_t __picorv32_rdcycle(void)
{
    uint32_t cyc;
    __asm__ volatile (".insn i 0x73, 2, %0, x0, -1024"
                      : "=r"(cyc));
    return cyc;
}

/* rd = q0 -- the interrupted PC, i.e. the IRQ return address.  Only
 * meaningful inside an interrupt handler. */
static inline uint32_t __picorv32_getq0(void)
{
    uint32_t pc;
    __asm__ volatile (".insn r 0x0b, 0, 0x00, %0, x0, x0"
                      : "=r"(pc));
    return pc;
}

/* ---- code placement ------------------------------------------------------ */

/* Run a function from BRAM: .itcm is shadowed out of flash by the startup
 * code, next to the IRQ entry stub. Use it for handlers on the
 * latency-sensitive path; everything else executes in place from flash,
 * where a cold cache-line fill costs ~500 clocks. */
#define __RAMFUNC __attribute__((section(".itcm"), noinline))

/* Data in the mailbox RAM, the one memory both cores see (picorv_soc.ld's
 * SHARED region, 0x60000000). Every other global exists once PER CORE -- the
 * same address means each core's own BRAM -- so anything the two cores are to
 * share must be marked:
 *
 *   __SHARED int mode = 3;        .shared: has an initial value, copied from
 *                                 flash by core 0's Reset_Handler
 *   __SHARED_BSS int result;      .shared_bss: no initial value, zeroed by
 *                                 core 0's Reset_Handler (and saves flash)
 *
 * Both sections are set up by core 0 only, before main() and so before core 1
 * can run; core 1's start-up never touches them. Both are needed: an
 * initialiser on a variable in a NOLOAD section would be silently discarded
 * by the linker. Shared variables are accessed with volatile and ipc.h's
 * ipc_barrier() where the order of stores matters (docs/dual-core-design.md,
 * "Synchronisation"). */
#define __SHARED     __attribute__((section(".shared")))
#define __SHARED_BSS __attribute__((section(".shared_bss")))

/* ---- interrupt control ----------------------------------------------- */

typedef void (*IRQHandler_t)(void);

/* Both defined by the device's startup code. */
/* __VECTOR_TABLE is volatile because it is rewritten at run time by
 * IRQ_SetVector() and read on every interrupt by the dispatcher: a rebind
 * has to take effect on the next dispatch, so the optimiser must never
 * assume the entries are the compile-time ones, and a write whose entry it
 * can see is overwritten again before any read must not be deleted. */
extern volatile IRQHandler_t __VECTOR_TABLE[32];  /* BRAM shadow, writable */
extern uint32_t     __irq_active;           /* line being dispatched */

/* PicoRV32's maskirq replaces the whole mask and returns the old one, so a
 * read-modify-write goes through an all-ones write first: momentarily
 * fully masked -- conservative -- then rewritten with the one bit changed. */
static inline void IRQ_EnableIRQ(IRQn_Type IRQn)
{
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old & ~(1u << IRQn));
}

static inline void IRQ_DisableIRQ(IRQn_Type IRQn)
{
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old | (1u << IRQn));
}

/* 1 if the line is unmasked, 0 if masked. */
static inline uint32_t IRQ_GetEnableIRQ(IRQn_Type IRQn)
{
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old);
    return ((old >> IRQn) & 1u) ^ 1u;
}

/* Rebind a line at runtime by writing the BRAM vector table; takes effect
 * on the next dispatch. The link-time way is to define the weak
 * <Name>_IRQHandler instead. */
static inline void IRQ_SetVector(IRQn_Type IRQn, IRQHandler_t handler)
{
    __VECTOR_TABLE[IRQn] = handler;
}

static inline IRQHandler_t IRQ_GetVector(IRQn_Type IRQn)
{
    return __VECTOR_TABLE[IRQn];
}

/* The line currently being dispatched. Handlers take no argument, so one
 * shared between lines uses this to tell them apart. Stale outside a
 * handler. */
static inline IRQn_Type IRQ_GetActive(void)
{
    return (IRQn_Type)__irq_active;
}

/* ---- built-in timer ---------------------------------------------------- */

/* Raise Timer_IRQn after `cycles` clock cycles. This is a ONE-SHOT countdown
 * (rtl/vendor/picorv32.v:1917-1919): the handler must call it again to get a
 * periodic tick. Returns the count that was still remaining. */
static inline uint32_t Timer_Config(uint32_t cycles)
{
    return __picorv32_timer(cycles);
}

/* Wait for an interrupt; returns the pending irq mask. */
static inline uint32_t __WFI(void)
{
    return __picorv32_waitirq();
}

#else /* __ASSEMBLER__ */

/* rd = q[q]; q index (x0..x3) goes in the rs1 field */
.macro GETQ rd, q
    .insn r 0x0b, 0, 0x00, \rd, \q, x0
.endm

/* q[q] = rd; q index (x0..x3) goes in the rd field */
.macro SETQ q, rd
    .insn r 0x0b, 0, 0x01, \q, \rd, x0
.endm

/* return from irq; rs1 is forced to q0 by hardware */
.macro RETIRQ
    .insn r 0x0b, 0, 0x02, x0, x0, x0
.endm

/* rd = old mask; mask = rs1 */
.macro MASKIRQ rd, rs
    .insn r 0x0b, 0, 0x03, \rd, \rs, x0
.endm

/* rd = pending irq mask */
.macro WAITIRQ rd
    .insn r 0x0b, 0, 0x04, \rd, x0, x0
.endm

/* rd = old timer; timer = rs1 */
.macro TIMER rd, rs
    .insn r 0x0b, 0, 0x05, \rd, \rs, x0
.endm

#endif /* __ASSEMBLER__ */

#endif /* CORE_PICORV32_H */
