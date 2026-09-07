/* Reset handler. Executes in place from QSPI flash at 0x00400000, copies the
 * application into BRAM, then jumps to main() which runs entirely from BRAM.
 *
 * Every instruction here is fetched over SPI at ~2.5us apiece, so the loops are
 * kept short deliberately -- see the boot-time note in the plan.
 */

    .section .boot, "ax"
    .global _start
    .type   _start, @function

_start:
    /* 1. Stack pointer -> top of BRAM.  (The core also preloads x2 from the
     *    STACKADDR parameter; this is the authoritative copy.) */
    la      sp, _stack_top

    /* 2. Global pointer.  norelax so the assembler does not "optimise" this
     *    into a gp-relative load of gp itself. */
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    /* 3. Copy .text/.rodata/.data from flash (LMA) into BRAM (VMA).
     *    a0 = src, a1 = dst, a2 = dst end.  Word-aligned by link.ld. */
    la      a0, _app_load_start
    la      a1, _stext
    la      a2, _edata
1:  bgeu    a1, a2, 2f
    lw      t0, 0(a0)
    sw      t0, 0(a1)
    addi    a0, a0, 4
    addi    a1, a1, 4
    j       1b

    /* 4. Zero .bss. */
2:  la      a0, _sbss
    la      a1, _ebss
3:  bgeu    a0, a1, 4f
    sw      zero, 0(a0)
    addi    a0, a0, 4
    j       3b

    /* 5. Hand control to BRAM.  Absolute jump: main's VMA is in BRAM, while we
     *    are still executing up in the flash window. */
4:  la      t0, main
    jalr    ra, t0

    /* main() must not return; park with the LEDs lit if it does. */
    li      t0, 0x02000000
    li      t1, 0xffff
    sw      t1, 0(t0)
5:  j       5b

    .size _start, . - _start
