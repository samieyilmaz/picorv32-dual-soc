/* Startup code for the PicoRV32 SoC -- the counterpart of a CMSIS
 * startup_<device>.S. Two entry points, both fixed by rtl/soc.v parameters
 * and pinned by picorv_soc.ld:
 *
 *   Reset_Handler  APP_ENTRY_ADDR = 0x08001000   .boot, XIP from flash
 *   _irq_stub      PROGADDR_IRQ   = 0x20000080   .itcm.entry, BRAM
 *
 * The vector table, default handlers and C dispatcher are in
 * irq_picorv_soc.c.
 */

#include "picorv_soc.h"

/* ---- reset ---------------------------------------------------------------- */

/* Executes in place from QSPI flash, shadows the IRQ vector table +
 * dispatcher (.isr_vector + .itcm) from flash into BRAM before .data is
 * copied -- and before interrupts can fire -- then zeroes .bss, calls
 * SystemInit() and jumps to main(), which also executes in place from
 * flash, through the read-only cache.
 *
 * Every instruction here is fetched over SPI at ~2.5us on a cold miss, so the
 * loops are kept short deliberately -- see the boot-time note in the plan.
 * Once the cache warms up, repeat fetches are cheap.
 */

    .section .boot, "ax"
    .global Reset_Handler
    .type   Reset_Handler, @function

Reset_Handler:
    /* 1. Stack pointer -> top of BRAM.  (The core also preloads x2 from the
     *    STACKADDR parameter; this is the authoritative copy.) */
    la      sp, _stack_top

    /* 2. Global pointer.  norelax so the assembler does not "optimise" this
     *    into a gp-relative load of gp itself. */
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    /* 3. Copy the IRQ header (.isr_vector + .itcm) from flash (LMA) into
     *    BRAM (VMA).  Contiguous in both address spaces, so one loop
     *    covers both.  Must precede any maskirq; irq_mask resets to
     *    all-ones (picorv32.v:1473) so nothing can fire before then. */
    la      a0, _ivt_load_start
    la      a1, _sivt
    la      a2, _eitcm
1:  bgeu    a1, a2, 2f
    lw      t0, 0(a0)
    sw      t0, 0(a1)
    addi    a0, a0, 4
    addi    a1, a1, 4
    j       1b

    /* 4. Copy .data from flash (LMA) into BRAM (VMA).  .text/.rodata execute
     *    in place and are not copied.
     *    a0 = src, a1 = dst, a2 = dst end.  Word-aligned by the linker script. */
2:  la      a0, _data_load_start
    la      a1, _sdata
    la      a2, _edata
3:  bgeu    a1, a2, 4f
    lw      t0, 0(a0)
    sw      t0, 0(a1)
    addi    a0, a0, 4
    addi    a1, a1, 4
    j       3b

    /* 5. Zero .bss. */
4:  la      a0, _sbss
    la      a1, _ebss
5:  bgeu    a0, a1, 6f
    sw      zero, 0(a0)
    addi    a0, a0, 4
    j       5b

    /* 6. SystemInit, then main.  Absolute jumps: .boot, SystemInit and main
     *    are all in flash but not guaranteed adjacent. */
6:  la      t0, SystemInit
    jalr    ra, t0
    la      t0, main
    jalr    ra, t0

    /* main() must not return; park with the LEDs lit if it does. */
    li      t0, GPIO_BASE
    li      t1, 0xffff
    sw      t1, 0(t0)
7:  j       7b

    .size Reset_Handler, . - Reset_Handler

/* ---- interrupt entry -------------------------------------------------------- */

/* The single hardware entry point. On IRQ entry the core hands us
 * q0 = return address and q1 = pending bitmask and saves NOTHING else,
 * so this stub builds the entire context frame by hand.
 *
 * Only the caller-saved set plus sp is saved (x1, x2, x5-x7, x10-x17,
 * x28-x31 = 17 words): everything below the jal is ABI-compliant C and
 * s0-s11 are preserved by the C callee (irq_dispatch).
 *
 * .itcm.entry, not .itcm: the linker script places this input section
 * first so the stub sits at exactly PROGADDR_IRQ, whatever the link order
 * of __RAMFUNC code from other objects.
 */

    .section .itcm.entry, "ax"
    .align 2
    .global _irq_stub
    .type   _irq_stub, @function

_irq_stub:
    /* q0 is NEVER written here: retirq implicitly uses it as rs1 to get
     * back to the interrupted PC.  q2/q3 are the scratch pair. */
    /* The core_picorv32.h macros take the q index as a register whose NUMBER
     * is the index (x0..x3), since plain rv32i binutils knows no q names:
     * SETQ x2, x1 encodes exactly "q2 = x1". */
    SETQ  x2, x1               /* stash ra in q2; x1 becomes the only scratch reg */
    la    x1, irq_save         /* auipc+addi, clobbers x1 only */
    sw    x2,  4(x1)           /* sp */
    sw    x5,  8(x1)           /* t0-t2 */
    sw    x6, 12(x1)
    sw    x7, 16(x1)
    sw    x10, 20(x1)          /* a0-a7 */
    sw    x11, 24(x1)
    sw    x12, 28(x1)
    sw    x13, 32(x1)
    sw    x14, 36(x1)
    sw    x15, 40(x1)
    sw    x16, 44(x1)
    sw    x17, 48(x1)
    sw    x28, 52(x1)          /* t3-t6 */
    sw    x29, 56(x1)
    sw    x30, 60(x1)
    sw    x31, 64(x1)
    GETQ  x5, x2               /* recover original ra from q2 */
    sw    x5,  0(x1)
    GETQ  a0, x1               /* a0 = q1 pending bitmask -> first C argument */
    /* No nesting: irq_active blocks re-entry until retirq, so one 1 KB
     * IRQ stack suffices and "priority" has no preemptive meaning here. */
    la    sp, _irq_stack_top   /* dedicated IRQ stack; no nesting, one is enough */
    jal   ra, irq_dispatch     /* handlers must follow the ABI: an asm ISR
                                * clobbering s0-s11 without saving corrupts
                                * the interrupted code silently */
    la    x1, irq_save
    lw    x2,  4(x1)
    lw    x5,  8(x1)
    lw    x6, 12(x1)
    lw    x7, 16(x1)
    lw    x10, 20(x1)
    lw    x11, 24(x1)
    lw    x12, 28(x1)
    lw    x13, 32(x1)
    lw    x14, 36(x1)
    lw    x15, 40(x1)
    lw    x16, 44(x1)
    lw    x17, 48(x1)
    lw    x28, 52(x1)
    lw    x29, 56(x1)
    lw    x30, 60(x1)
    lw    x31, 64(x1)
    lw    x1,  0(x1)           /* ra last: x1 is the base register until here */
    RETIRQ                     /* implicitly returns to q0 */

    .size _irq_stub, . - _irq_stub
