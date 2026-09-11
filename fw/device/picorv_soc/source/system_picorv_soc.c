/* System configuration for the PicoRV32 SoC -- the counterpart of a CMSIS
 * system_<device>.c.
 */

#include "picorv_soc.h"

uint32_t SystemCoreClock = SYS_CLK_HZ;

__attribute__((weak)) void SystemInit(void)
{
}
