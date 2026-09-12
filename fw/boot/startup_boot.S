/* Startup code for the UART bootloader -- the boot ROM's counterpart of
 * fw/device/picorv_soc/source/startup_picorv_soc.S, entered directly at
 * PROGADDR_RESET = 0x1FFF0000 (bootloader.ld pins _start there).
 *
 * Far simpler than the app's Reset_Handler: no IRQ vector table to shadow,
 * because the bootloader never unmasks IRQs (irq_mask resets to
 * all-ones, rtl/vendor/picorv32.v:1473) -- boot_main() runs to completion
 * (or jumps to the app) with interrupts permanently masked. Just set up
 * sp/gp, copy .data from ROM into RAM, zero .bss, and call boot_main().
 */

#include "picorv_soc.h"

    .section .text.startup_boot, "ax"
    .global _start
    .type   _start, @function

_start:
    /* 1. Stack pointer -> top of bootloader RAM. (The core also preloads
     *    x2 from STACKADDR = 0x20010000, the same address; this is the
     *    authoritative copy.) */
    la      sp, _stack_top

    /* 2. Global pointer. norelax so the assembler does not "optimise" this
     *    into a gp-relative load of gp itself. */
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop

    /* 3. Copy .data from ROM (LMA) into RAM (VMA). .text/.rodata execute
     *    in place and are not copied.
     *    a0 = src, a1 = dst, a2 = dst end. Word-aligned by bootloader.ld. */
    la      a0, _data_load_start
    la      a1, _sdata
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

    /* 5. boot_main() must not return; park if it somehow does. */
4:  la      t0, boot_main
    jalr    ra, t0
5:  j       5b

    .size _start, . - _start
