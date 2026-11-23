/* Host-test stand-in for fw/sdk/hal/clock/clock.h: only the divider macro the
 * driver uses (value is irrelevant to the software card). */
#ifndef CLOCK_H
#define CLOCK_H
#include <stdint.h>
#define CLOCK_HALFPERIOD_DIV(sysclk, hz) ((uint32_t)(((sysclk) / (2u * (hz))) - 1u))
#endif
