/* System configuration for the PicoRV32 SoC -- the counterpart of a CMSIS
 * system_<device>.h.
 */

#ifndef SYSTEM_PICORV_SOC_H
#define SYSTEM_PICORV_SOC_H

#include <stdint.h>

/* System clock in Hz. Fixed in the bitstream; nothing to configure. */
extern uint32_t SystemCoreClock;

/* Called by Reset_Handler after .data is copied and .bss zeroed, right
 * before main() -- so unlike CMSIS it may use initialised globals. Weak and
 * empty by default; a program may override it. */
void SystemInit(void);

#endif /* SYSTEM_PICORV_SOC_H */
