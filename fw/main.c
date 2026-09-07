/* Application. Runs entirely from BRAM after boot.S copies it out of flash. */

#include <stdint.h>

#define LEDS       (*(volatile uint32_t *)0x02000000)
#define UART_DIV   (*(volatile uint32_t *)0x03000000)
#define UART_DATA  (*(volatile uint32_t *)0x03000004)

#define SYS_CLK_HZ 50000000u
#define BAUD       115200u

/* Overridden by the simulation build: the hardware values are far too slow to
 * reach an LED transition inside a reasonable number of simulated cycles. */
#ifndef DELAY_COUNT
#define DELAY_COUNT 1000000u
#endif
#ifndef UART_DIV_VAL
#define UART_DIV_VAL (SYS_CLK_HZ / BAUD)
#endif

/* Proof that the copy actually happened: this one lives in .data (initialised,
 * so it has to be copied out of flash) and this one in .bss (has to be zeroed). */
static volatile uint32_t data_canary = 0xC0FFEE00u;
static volatile uint32_t bss_canary;

static void uart_putc(char c)
{
    if (c == '\n')
        UART_DATA = '\r';
    UART_DATA = (uint32_t)(uint8_t)c;
}

static void uart_puts(const char *s)
{
    while (*s)
        uart_putc(*s++);
}

static void uart_puthex(uint32_t v)
{
    static const char hex[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4)
        uart_putc(hex[(v >> i) & 0xf]);
}

/* Volatile counter so -Os cannot delete the loop. */
static void delay(void)
{
    for (volatile uint32_t i = 0; i < DELAY_COUNT; i++)
        ;
}

int main(void)
{
    UART_DIV = UART_DIV_VAL;        /* constant-folded: no libgcc divide */

    uart_puts("\npicorv32: running from BRAM\n");
    uart_puts(".data ");
    uart_puthex(data_canary);
    uart_puts(data_canary == 0xC0FFEE00u ? " OK\n" : " BAD\n");
    uart_puts(".bss  ");
    uart_puthex(bss_canary);
    uart_puts(bss_canary == 0u ? " OK\n" : " BAD\n");

    /* Walking bit across LD0..LD15. */
    uint32_t pattern = 1;
    for (;;) {
        LEDS = pattern;
        pattern <<= 1;
        if (pattern > 0x8000u)
            pattern = 1;
        delay();
    }
}
