/**
 * @file core_picorv32.h
 * @brief Access to the PicoRV32 CPU: interrupt control, the one-shot timer,
 *        the cycle counter and code/data placement attributes.
 *
 * It knows the core (its custom interrupt instructions, the 32-line interrupt
 * mask, the built-in timer) but nothing about the SoC around it. Do not
 * include it directly: include picorv_soc.h, which defines #IRQn_Type first
 * and then pulls this in.
 *
 * In assembly files the same header provides the custom instructions as
 * macros (GETQ, SETQ, RETIRQ, MASKIRQ, WAITIRQ, TIMER), because the plain
 * RV32I assembler has no mnemonics for them.
 */

#ifndef CORE_PICORV32_H
#define CORE_PICORV32_H

#ifndef __ASSEMBLER__

#include <stdint.h>

/* The custom instructions (getq, setq, retirq, maskirq, waitirq, timer) all
 * live in the CUSTOM0 opcode (0x0b) with funct3 = 0; the funct7 field
 * selects the operation. Plain -march=rv32i binutils has no mnemonics for
 * them, so every use is spelled out as a GNU as `.insn r` directive: through
 * the macros at the bottom of this file in .S files, and through the inline
 * asm intrinsics below in C. The encodings mirror the decoder in
 * rtl/vendor/picorv32.v; a wrong funct7 still assembles cleanly, just into
 * a different custom op, so keep this file in sync with the RTL. */

/** @name Intrinsics
 *  One function per custom CPU instruction. @{ */

/**
 * @brief Replace the interrupt mask and return the old one.
 * @param mask New mask. A set bit masks (disables) that line.
 * @return The previous mask.
 */
static inline uint32_t __picorv32_maskirq(uint32_t mask)
{
    /* rd = old mask; mask = rs1. A SET bit masks the line. */
    uint32_t old;
    __asm__ volatile (".insn r 0x0b, 0, 0x03, %0, %1, x0"
                      : "=r"(old) : "r"(mask));
    return old;
}

/**
 * @brief Set the built-in one-shot timer and return the old count.
 * @param cycles Cycles until the timer interrupt; 0 turns the timer off.
 * @return The count that was still remaining.
 */
static inline uint32_t __picorv32_timer(uint32_t cycles)
{
    /* rd = old timer; timer = rs1 */
    uint32_t old;
    __asm__ volatile (".insn r 0x0b, 0, 0x05, %0, %1, x0"
                      : "=r"(old) : "r"(cycles));
    return old;
}

/**
 * @brief Halt the core until an interrupt line is pending.
 * @return The pending interrupt mask. It returns when any line is pending,
 *         whether or not that line is unmasked.
 */
static inline uint32_t __picorv32_waitirq(void)
{
    /* rd = pending irq mask */
    uint32_t pending;
    __asm__ volatile (".insn r 0x0b, 0, 0x04, %0, x0, x0"
                      : "=r"(pending));
    return pending;
}

/**
 * @brief Read the free-running cycle counter.
 * @return Cycles since reset; wraps after about 85 s at 50 MHz.
 */
static inline uint32_t __picorv32_rdcycle(void)
{
    /* This is the plain (non-custom) RISC-V "rdcycle" pseudo-instruction --
     * csrrs rd, 0xC00, x0 -- which plain rv32i binutils has no mnemonic for
     * either, since picorv32 implements no standard CSRs except this one
     * counter (ENABLE_COUNTERS=1, rtl/vendor/picorv32.v:1079): opcode SYSTEM
     * (0x73), funct3 CSRRS (2), rs1 = x0, csr = 0xC00. The CSR address rides
     * in the .insn i immediate field, which packs it as a signed 12-bit
     * value -- 0xC00 two's-complement is -1024, not 0xC00 itself. */
    uint32_t cyc;
    __asm__ volatile (".insn i 0x73, 2, %0, x0, -1024"
                      : "=r"(cyc));
    return cyc;
}

/**
 * @brief Read the interrupted program counter.
 *
 * Only meaningful inside an interrupt handler.
 *
 * @return The address the interrupt return will resume at.
 */
static inline uint32_t __picorv32_getq0(void)
{
    /* rd = q0. q0 is only written on interrupt entry, so a function called
     * from a handler still reads the right value. */
    uint32_t pc;
    __asm__ volatile (".insn r 0x0b, 0, 0x00, %0, x0, x0"
                      : "=r"(pc));
    return pc;
}
/** @} */

/** @name Code and data placement @{ */

/**
 * @brief Place a function in RAM instead of executing it in place from flash.
 *
 * Use it for interrupt handlers on the latency-sensitive path. Everything else
 * runs from flash, where a cold cache-line fill costs about 500 clocks.
 */
#define __RAMFUNC __attribute__((section(".itcm"), noinline))

/**
 * @brief Place a variable in the mailbox RAM, the one memory both cores see.
 *
 * Every other global exists once per core. Use this for a variable that has an
 * initial value; core 0 copies it from flash before `main()`:
 * @code
 * __SHARED int mode = 3;
 * @endcode
 */
#define __SHARED     __attribute__((section(".shared")))

/**
 * @brief Place a variable without an initial value in the mailbox RAM.
 *
 * Core 0 zeroes it before `main()`; it takes no space in flash:
 * @code
 * __SHARED_BSS int result;
 * @endcode
 * An initialiser on such a variable is silently discarded by the linker, so
 * choose between this and #__SHARED by whether you need an initial value.
 * Access shared variables as `volatile` and use ipc_barrier() (ipc.h) where
 * the order of stores matters.
 */
#define __SHARED_BSS __attribute__((section(".shared_bss")))
/** @} */

/** @name Interrupt control @{ */

/** Type of an interrupt handler: no argument, no result. */
typedef void (*IRQHandler_t)(void);

/* __VECTOR_TABLE is volatile because it is rewritten at run time by
 * IRQ_SetVector() and read on every interrupt by the dispatcher: a rebind
 * has to take effect on the next dispatch, so the optimiser must never
 * assume the entries are the compile-time ones, and a write whose entry it
 * can see is overwritten again before any read must not be deleted. */

/** Handler table, one entry per interrupt line, in writable RAM. */
extern volatile IRQHandler_t __VECTOR_TABLE[32];

/** Line currently being dispatched. Stale outside a handler; use IRQ_GetActive(). */
extern uint32_t __irq_active;

/**
 * @brief Unmask an interrupt line.
 * @param IRQn Line to enable.
 */
static inline void IRQ_EnableIRQ(IRQn_Type IRQn)
{
    /* maskirq replaces the whole mask and returns the old one, so a
     * read-modify-write goes through an all-ones write first: momentarily
     * fully masked -- conservative -- then rewritten with the one bit
     * changed. */
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old & ~(1u << IRQn));
}

/**
 * @brief Mask an interrupt line.
 * @param IRQn Line to disable.
 */
static inline void IRQ_DisableIRQ(IRQn_Type IRQn)
{
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old | (1u << IRQn));
}

/**
 * @brief Test whether an interrupt line is unmasked.
 * @param IRQn Line to test.
 * @return 1 if the line is enabled, 0 if it is masked.
 */
static inline uint32_t IRQ_GetEnableIRQ(IRQn_Type IRQn)
{
    /* The mask holds a SET bit for a masked line, so the result is inverted. */
    uint32_t old = __picorv32_maskirq(0xFFFFFFFFu);
    __picorv32_maskirq(old);
    return ((old >> IRQn) & 1u) ^ 1u;
}

/**
 * @brief Bind a handler to a line at run time.
 *
 * Takes effect on the next dispatch. The link-time alternative is to define
 * the weak `<Name>_IRQHandler` function (see irq.h).
 *
 * @param IRQn    Line to bind.
 * @param handler Function to call.
 */
static inline void IRQ_SetVector(IRQn_Type IRQn, IRQHandler_t handler)
{
    __VECTOR_TABLE[IRQn] = handler;
}

/**
 * @brief Read the handler bound to a line.
 * @param IRQn Line to look up.
 * @return The bound handler.
 */
static inline IRQHandler_t IRQ_GetVector(IRQn_Type IRQn)
{
    return __VECTOR_TABLE[IRQn];
}

/**
 * @brief Find out which line the running handler was called for.
 *
 * Handlers take no argument, so one handler shared between lines uses this
 * to tell them apart. Meaningless outside a handler.
 *
 * @return The line being dispatched.
 */
static inline IRQn_Type IRQ_GetActive(void)
{
    /* Written by irq_dispatch() before each handler call. */
    return (IRQn_Type)__irq_active;
}
/** @} */

/** @name Built-in timer @{ */

/**
 * @brief Raise #Timer_IRQn after a number of clock cycles.
 *
 * The timer is a one-shot countdown: call it again from the handler for a
 * periodic tick.
 *
 * @param cycles Cycles until the interrupt; 0 turns the timer off.
 * @return The count that was still remaining.
 */
static inline uint32_t Timer_Config(uint32_t cycles)
{
    /* A ONE-SHOT countdown (rtl/vendor/picorv32.v:1917-1919): the handler
     * must call it again to get a periodic tick. */
    return __picorv32_timer(cycles);
}

/**
 * @brief Halt the core until an interrupt line is pending.
 * @return The pending interrupt mask. It returns when any line is pending,
 *         whether or not that line is unmasked.
 */
static inline uint32_t __WFI(void)
{
    return __picorv32_waitirq();
}
/** @} */

#else /* __ASSEMBLER__ */

/* The custom instructions (getq, setq, retirq, maskirq, waitirq, timer) all
 * live in the CUSTOM0 opcode (0x0b) with funct3 = 0; the funct7 field
 * selects the operation. Plain -march=rv32i binutils has no mnemonics for
 * them, so every use must be spelled out as a GNU as `.insn r` directive.
 * The encodings mirror the decoder in rtl/vendor/picorv32.v, and a wrong
 * funct7 still assembles cleanly, just into a different custom op, so keep
 * this file in sync with the RTL. Note that retirq
 * ignores the assembled rs1 (hardware forces q0), and that in getq/setq the
 * q register index (0..3) rides in the rs1/rd field respectively. */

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
