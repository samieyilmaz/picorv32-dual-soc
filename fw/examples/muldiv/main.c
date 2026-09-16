/* muldiv: RV32M bring-up check. Runs a fixed table of MUL/MULH/DIV/REM
 * cases -- chosen to cover sign combinations plus the two results the
 * RISC-V spec fixes for DIV/REM's edge cases (divide-by-zero and
 * INT32_MIN / -1 overflow) -- and prints each operand pair and result
 * over UART. Expected values (computed on the host, not the board) are
 * recorded alongside each case; a hardware run is a mechanical diff
 * against them, not mental math. There is nothing IRQ-driven here: this
 * is a one-shot check, not a running demo.
 */

#include "picorv_soc.h"
#include "uart.h"

typedef struct {
    int32_t a, b;
} case_t;

static const case_t cases[] = {
    /* a            b   mul        mulh       div        rem       */
    {          6,   7 }, /* 0x0000002a 0x00000000 0x00000000 0x00000006 */
    {         -6,   7 }, /* 0xffffffd6 0xffffffff 0x00000000 0xfffffffa */
    {      70000, 70000 }, /* 0x24101100 0x00000001 0x00000001 0x00000000 -- exercises the high word */
    {        100,   7 }, /* 0x000002bc 0x00000000 0x0000000e 0x00000002 */
    {       -100,   7 }, /* 0xfffffd44 0xffffffff 0xfffffff2 0xfffffffe */
    {          1,   0 }, /* 0x00000000 0x00000000 0xffffffff 0x00000001 -- div/rem by zero */
    { INT32_MIN,  -1 }, /* 0x80000000 0x00000000 0x80000000 0x00000000 -- overflow case */
};

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    uart_init();
    uart_puts("muldiv: RV32M check\r\n");

    for (unsigned i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        int32_t a = cases[i].a, b = cases[i].b;
        int32_t mul_r  = a * b;
        int32_t mulh_r = (int32_t)(((int64_t)a * (int64_t)b) >> 32);
        /* b == 0 makes '/' and '%' undefined per the C standard, but GCC
         * for RV32IM doesn't insert a zero-check -- it lowers straight to
         * DIV/REM, whose result on b == 0 is exactly what the RISC-V spec
         * fixes (-1 and a respectively). That hardware behavior is the
         * point of this case, not an oversight. */
        int32_t div_r  = a / b;
        int32_t rem_r  = a % b;

        uart_puts("a="); uart_puthex((uint32_t)a);
        uart_puts(" b="); uart_puthex((uint32_t)b);
        uart_puts(" mul=");  uart_puthex((uint32_t)mul_r);
        uart_puts(" mulh="); uart_puthex((uint32_t)mulh_r);
        uart_puts(" div=");  uart_puthex((uint32_t)div_r);
        uart_puts(" rem=");  uart_puthex((uint32_t)rem_r);
        uart_puts("\r\n");
    }

    uart_puts("muldiv: done\r\n");

    for (;;) {
        __asm__ volatile ("");
    }
}
