/* Device header for the PicoRV32 SoC in rtl/soc.v -- the counterpart of a
 * CMSIS <device>.h, and the one header a program includes. Mirrors the
 * memory map decoded in rtl/soc.v -- keep the two in sync.
 */

#ifndef PICORV_SOC_H
#define PICORV_SOC_H

/* Base addresses: unsuffixed so the startup assembly can use them too. */
#define SPIMEM_BASE   0x02000000
#define UART_BASE     0x02000004
#define GPIO_BASE     0x03000000
#define SWITCH_BASE   0x03000010
#define BUTTON_BASE   0x03000020

#ifndef __ASSEMBLER__

#include <stdint.h>

#define SYS_CLK_HZ    50000000u

/* Interrupt numbers == bit positions in the core's mask/pending words.
 * 0-2 are core-internal (rtl/vendor/picorv32.v localparams irq_timer,
 * irq_ebreak, irq_buserror); 3-31 are cpu_irq[31:3] in rtl/soc.v. 3 and 4
 * are wired to the gpio_in blocks below; 5-31 are still tied off. */
typedef enum {
    Timer_IRQn    = 0,  /* built-in one-shot timer         */
    Ebreak_IRQn   = 1,  /* EBREAK / illegal instruction    */
    BusError_IRQn = 2,  /* misaligned / bus error          */
    Switch_IRQn   = 3,  /* SWITCH gpio_in: |PEND            */
    Button_IRQn   = 4,  /* BUTTON gpio_in: |PEND            */
    IRQ5_IRQn     = 5,
    IRQ6_IRQn     = 6,
    IRQ7_IRQn     = 7,
    IRQ8_IRQn     = 8,
    IRQ9_IRQn     = 9,
    IRQ10_IRQn    = 10,
    IRQ11_IRQn    = 11,
    IRQ12_IRQn    = 12,
    IRQ13_IRQn    = 13,
    IRQ14_IRQn    = 14,
    IRQ15_IRQn    = 15,
    IRQ16_IRQn    = 16,
    IRQ17_IRQn    = 17,
    IRQ18_IRQn    = 18,
    IRQ19_IRQn    = 19,
    IRQ20_IRQn    = 20,
    IRQ21_IRQn    = 21,
    IRQ22_IRQn    = 22,
    IRQ23_IRQn    = 23,
    IRQ24_IRQn    = 24,
    IRQ25_IRQn    = 25,
    IRQ26_IRQn    = 26,
    IRQ27_IRQn    = 27,
    IRQ28_IRQn    = 28,
    IRQ29_IRQn    = 29,
    IRQ30_IRQn    = 30,
    IRQ31_IRQn    = 31,
} IRQn_Type;

/* Peripheral registers. */
typedef struct {
    volatile uint32_t CFG;      /* 0x02000000  quad/DDR/dummy-cycle enable */
} SPIMEM_TypeDef;

typedef struct {
    volatile uint32_t DIV;      /* 0x02000004  clock divider, SYS_CLK_HZ / baud */
    volatile uint32_t DATA;     /* 0x02000008  write: transmit one byte */
} UART_TypeDef;

typedef struct {
    volatile uint32_t OUT;      /* 0x03000000  bits [15:0] -> LD0..LD15 */
} GPIO_TypeDef;

/* SWITCH (0x03000010, 16 pins) and BUTTON (0x03000020, 4 pins): two
 * instances of the same gpio_in block. DATA is the debounced level, CFG
 * holds 2 bits per pin (see GPIOIN_EDGE_* below), PEND is a sticky
 * write-1-to-clear edge flag whose OR drives the block's IRQ line. The
 * line is level-sensitive (rtl/soc.v LATCHED_IRQ), so a handler must
 * clear the bits it services -- see fw/drivers/gpio_in.h. */
typedef struct {
    volatile uint32_t DATA;     /* +0x0  RO     debounced pin levels, 1 = on/pressed */
    volatile uint32_t CFG;      /* +0x4  RW     2 bits/pin: CFG[2n]=rising, CFG[2n+1]=falling */
    volatile uint32_t PEND;     /* +0x8  RW1C   sticky edge flag per pin */
} GPIOIN_TypeDef;

#define SPIMEM        ((SPIMEM_TypeDef *)SPIMEM_BASE)
#define UART          ((UART_TypeDef *)UART_BASE)
#define GPIO          ((GPIO_TypeDef *)GPIO_BASE)
#define SWITCH        ((GPIOIN_TypeDef *)SWITCH_BASE)
#define BUTTON        ((GPIOIN_TypeDef *)BUTTON_BASE)

/* BUTTON bit assignment: bit 0 = U, 1 = L, 2 = R, 3 = D. */
#define BTN_U         (1u << 0)
#define BTN_L         (1u << 1)
#define BTN_R         (1u << 2)
#define BTN_D         (1u << 3)

/* Per-pin CFG edge modes, 2 bits each: bit0 = rising, bit1 = falling. */
#define GPIOIN_EDGE_NONE    0u
#define GPIOIN_EDGE_RISING  1u
#define GPIOIN_EDGE_FALLING 2u
#define GPIOIN_EDGE_BOTH    3u

/* Handlers the vector table binds by name. Each is weak in
 * irq_picorv_soc.c; a program overrides one by defining it. IRQ5..IRQ31
 * follow the same IRQ<n>_IRQHandler pattern. */
void Timer_IRQHandler(void);
void Ebreak_IRQHandler(void);
void BusError_IRQHandler(void);
void Switch_IRQHandler(void);
void Button_IRQHandler(void);

/* The defaults those weak names alias: Default_Handler counts and returns,
 * Fault_Handler reports over the UART and parks. */
void Default_Handler(void);
void Fault_Handler(void);

#endif /* !__ASSEMBLER__ */

#include "core_picorv32.h"

#ifndef __ASSEMBLER__
#include "system_picorv_soc.h"
#endif

#endif /* PICORV_SOC_H */
