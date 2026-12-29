/* System configuration for the PicoRV32 SoC: SystemCoreClock and the
 * default (weak, empty) SystemInit().
 */

#include "picorv_soc/picorv_soc.h"

uint32_t SystemCoreClock = SYS_CLK_HZ;

/* Deliberately does NOT clear BUSFAULT->PEND. That register is sticky
 * across the bootloader-to-app jump (rtl/soc/busfault.v has its own resetn,
 * separate from Reset_Handler running again), so a fault the boot ROM
 * caused would still be sitting there when the app enables BusFault_IRQn.
 * That is treated as a feature, not a race to paper over: if the boot ROM
 * ever touches an unmapped address, that is a real bug, and silently
 * clearing PEND here -- before the app has had a chance to read it -- would
 * hide it instead of surfacing it. Confirmed in simulation (make simisp,
 * the end-to-end UART ISP test that runs the real bootloader) that the
 * bootloader causes zero unmapped accesses, so this costs nothing in
 * practice; if that ever regresses, the app's first BusFault_IRQn dispatch
 * is exactly the loud failure this design wants. */
__attribute__((weak)) void SystemInit(void)
{
}
