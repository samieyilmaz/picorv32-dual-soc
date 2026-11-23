/**
 * @file irq.h
 * @brief Interrupt handlers a program can override, and the default ones.
 *
 * Each interrupt line has a handler named `<Name>_IRQHandler`. All of them are
 * weak: a program overrides one just by defining a function of that name.
 * Lines 6..31 follow the pattern `IRQ<n>_IRQHandler` (6, 7 and 8 are the IPC
 * FIFO, the IPC doorbell and the DMA; 9..31 are not wired). To rebind a line
 * at run time instead, use IRQ_SetVector() (core_picorv32.h).
 *
 * Handlers take no argument; use IRQ_GetActive() to learn which line a shared
 * handler is serving. The SWITCH, BUTTON and BUSFAULT lines are
 * level-sensitive: the handler must clear the pending bits it services, or it
 * is entered again immediately and forever.
 */

#ifndef PICORV_SOC_IRQ_H
#define PICORV_SOC_IRQ_H

/** Built-in timer expired (#Timer_IRQn). Default: Default_Handler(). */
void Timer_IRQHandler(void);

/** EBREAK or illegal instruction (#Ebreak_IRQn). Default: Fault_Handler(). */
void Ebreak_IRQHandler(void);

/** The core refused an access, e.g. a misaligned load (#BusError_IRQn). Default: Fault_Handler(). */
void BusError_IRQHandler(void);

/** A switch changed as configured (#Switch_IRQn). Default: Default_Handler(). */
void Switch_IRQHandler(void);

/** A button changed as configured (#Button_IRQn). Default: Default_Handler(). */
void Button_IRQHandler(void);

/**
 * @brief An access reached no peripheral (#BusFault_IRQn).
 *
 * Typically a stray or NULL pointer. Default: Fault_Handler(), because
 * silently ignoring it would hide the bug.
 */
void BusFault_IRQHandler(void);

/**
 * @brief Unmask the three fault lines: #Ebreak_IRQn, #BusError_IRQn and
 *        #BusFault_IRQn.
 *
 * Without it a stray pointer or an illegal instruction goes unreported. Call
 * it once at the start of `main()`; the default handler is Fault_Handler().
 */
void IRQ_EnableFaults(void);

/**
 * @brief Default for lines nobody handles: counts the interrupt and returns.
 *
 * The count is kept in `irq_unhandled_count`.
 */
void Default_Handler(void);

/**
 * @brief Default for fault lines: report over the UART and park the core.
 *
 * It prints the line, the address after the faulting instruction and, for a
 * bus fault, the faulting address and kind of access. The UART divider must
 * already be set (uart_init()) for the report to be readable.
 */
void Fault_Handler(void);

#endif /* PICORV_SOC_IRQ_H */
