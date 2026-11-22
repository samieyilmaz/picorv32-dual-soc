/* Startup code for the UART bootloader -- the boot ROM's counterpart of
 * fw/sdk/picorv_soc/source/startup_picorv_soc.S, entered directly at
 * PROGADDR_RESET = 0x1FFF0000 (bootloader.ld pins _start there).
 *
 * Far simpler than the app's Reset_Handler: no IRQ vector table to shadow,
 * because the bootloader never unmasks IRQs (irq_mask resets to
 * all-ones, rtl/vendor/picorv32.v:1473) -- boot_main() runs to completion
 * (or jumps to the app) with interrupts permanently masked. Just set up
 * sp/gp, copy .data from ROM into RAM, zero .bss, and call boot_main().
 *
 * The file also holds core 1's start-up stub (at the end), which shares the
 * ROM image but nothing else with the bootloader.
 */

#include "picorv_soc.h"

    .section .text.startup_boot, "ax"
    .global _start
    .type   _start, @function

_start:
    /* 1. Stack pointer -> top of bootloader RAM. (The core also preloads
     *    x2 from STACKADDR = 0x20008000, the same address; this is the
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

/* ---- core 1's reset vector ------------------------------------------------------ */

/* Core 1's PROGADDR_RESET (rtl/soc.v, PROGADDR_RESET_C1; bootloader.ld pins
 * this at 0x1FFF1F00, the last 256 bytes of the boot ROM). Core 1 is held in
 * reset until core 0 releases it (IPC->CORE1_RUN), and when it is, this is
 * the first thing it executes: report `started` -- the write core 0's
 * core1_start() waits for -- then jump to whatever core 0 put in
 * IPC->CORE1_ENTRY (the app's core1_entry, in flash).
 *
 * Deliberately minimal and registers only: no stack, no .data/.bss, and none
 * of the resources core 0's bootloader owns (the UART, the SPICFG flash
 * bit-bang, the bootloader's borrowed RAM at the top of BRAM). Core 1's own
 * BRAM is private, but a stub that needs none of it cannot get in anyone's
 * way, and the bootloader never runs on core 1 at all.
 *
 * C1_STATUS is writable by core 1 only (rtl/ipc.v) and reads 0 while core 1
 * is held, so the write below is the one-bit handshake. CORE1_ENTRY is read
 * AFTER it, not before: whatever the value, core 0 learns that core 1 is
 * alive and executing from the ROM. It reaches flash only at the jump, which
 * is why `started` does not depend on the flash at all. */

    .section .core1_stub, "ax"
    .global core1_stub
    .type   core1_stub, @function

core1_stub:
    li      t0, IPC_BASE
    li      t1, 1                     /* IPC_C1_STARTED (a C-only macro: it carries a u suffix) */
    sw      t1, IPC_C1_STATUS_OFF(t0)
    lw      t0, IPC_CORE1_ENTRY_OFF(t0)
    jr      t0

    .size core1_stub, . - core1_stub
