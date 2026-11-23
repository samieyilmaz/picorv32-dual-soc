/**
 * @file system.h
 * @brief System clock rate and the start-up hook a program may override.
 */

#ifndef PICORV_SOC_SYSTEM_H
#define PICORV_SOC_SYSTEM_H

#include <stdint.h>

/** System clock in Hz. Fixed in the bitstream; there is nothing to configure. */
extern uint32_t SystemCoreClock;

/**
 * @brief Start-up hook, called right before `main()`.
 *
 * Reset_Handler calls it after `.data` is copied and `.bss` is zeroed, so it
 * may use initialised globals. The default does nothing. A program overrides
 * it by defining a function of the same name.
 */
void SystemInit(void);

#endif /* PICORV_SOC_SYSTEM_H */
