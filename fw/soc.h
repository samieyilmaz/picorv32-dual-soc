/* Hardware register map for the PicoRV32 boot-to-BRAM SoC.
 * Mirrors the memory map decoded in rtl/soc.v -- keep the two in sync.
 */

#ifndef SOC_H
#define SOC_H

#include <stdint.h>

#define UART_DIV   (*(volatile uint32_t *)0x02000004)
#define UART_DATA  (*(volatile uint32_t *)0x02000008)
#define LEDS       (*(volatile uint32_t *)0x03000000)

#define SYS_CLK_HZ 50000000u

#endif
