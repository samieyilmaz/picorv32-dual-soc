/* The boot ROM image: core 0's trampoline plus core 1's start-up
 * stub, and nothing else. The hardware bootloader (rtl/boot/bootfsm.v) owns
 * the whole ISP boot; when it releases the tiles, core 0 enters here at
 * PROGADDR_RESET (0x1FFF0000) and this is all the "bootloader firmware"
 * there is: read the FSM's decision register and jump, or park. Every
 * fetch is from the ROM's BRAM port, so an erased or absent flash cannot
 * affect it, and the flash window is not touched before the jump -- the
 * app's first window fetch lands in a cache that was inside a reset-held
 * tile the whole time (docs/boot-fsm-design.md).
 *
 * Core 1's stub below is the only copy since the C bootloader's
 * startup_boot.S was deleted: report `started`, then jump to IPC's
 * CORE1_ENTRY. PROGADDR_RESET_C1 pins it at 0x1FFF1F00
 * (trampoline.ld, CORE1_STUB_ADDR in picorv_soc.h).
 */

#include "picorv_soc/picorv_soc.h"

    .section .text.trampoline, "ax"
    .global _start
    .type   _start, @function

_start:
    /* BOOTSTS_FLAG: 1 = the FSM proved an app is present and set the entry.
     * 0 is unreachable in a correct release and exists as the fail-safe:
     * a released-with-no-app core parks instead of executing erased flash. */
    li      t0, BOOTSTS_BASE
    lw      t1, BOOTSTS_FLAG_OFF(t0)
    beqz    t1, park
    lw      t1, BOOTSTS_ENTRY_OFF(t0)
    jr      t1
park:
    j       park

    .size _start, . - _start

/* ---- core 1's reset vector --------------------------------------------- */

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
