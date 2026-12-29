/* Console and start-up for the benchmarks: no libc, so nothing in the numbers
 * depends on how the toolchain's library was built. */

#include <stdarg.h>
#include "bench.h"
#include "hal/uart/uart.h"

extern uint32_t _sramcode __attribute__((weak)), _eramcode __attribute__((weak)),
                _lramcode __attribute__((weak));

/* Keeps .data from being empty: ld would then place its image at its RAM
 * address and the .bin would span the gap. */
static volatile uint32_t in_data = 1;

void bench_init(void)
{
    in_data = 0;
    volatile uint32_t *d = &_sramcode;
    const uint32_t *s = &_lramcode;
    while ((uintptr_t)d < (uintptr_t)&_eramcode)
        *d++ = *s++;
}

static int on_console(void)
{
    return IPC->CORE_ID == 0;            /* the UART is core 0's */
}

int putchar(int c)          { if (on_console()) uart_putc((char)c); return c; }
int puts(const char *s)     { while (*s) putchar(*s++); return putchar('\n'); }

static void number(uint32_t v, unsigned base, int width, char pad)
{
    char b[12];
    int n = 0;
    do { b[n++] = "0123456789abcdef"[v % base]; v /= base; } while (v);
    while (width-- > n) putchar(pad);
    while (n) putchar(b[--n]);
}

/* %d %u %x %c %s, a width, a leading 0, l. %f prints "-": the callers' own
 * floating-point results are not used, bench_result() has the cycles. */
int printf(const char *f, ...)
{
    va_list a;
    va_start(a, f);
    for (; *f; f++) {
        if (*f != '%') { putchar(*f); continue; }
        char pad = ' ';
        int width = 0;
        if (*++f == '0') pad = '0';
        for (; (*f >= '0' && *f <= '9') || *f == '.' || *f == 'l'; f++)
            if (*f >= '0' && *f <= '9') width = width * 10 + *f - '0';
        switch (*f) {
        case 'd': {
            int32_t v = va_arg(a, int32_t);
            if (v < 0) { putchar('-'); v = -v; }
            number((uint32_t)v, 10, width, pad);
            break;
        }
        case 'u': number(va_arg(a, uint32_t), 10, width, pad); break;
        case 'x': number(va_arg(a, uint32_t), 16, width, pad); break;
        case 'c': putchar(va_arg(a, int)); break;
        case 's': for (const char *s = va_arg(a, const char *); *s; s++) putchar(*s); break;
        case 'f': (void)va_arg(a, double); putchar('-'); break;
        default:  putchar(*f);
        }
    }
    va_end(a);
    return 0;
}

void bench_result(unsigned cores, uint32_t runs, uint32_t cycles, int ok)
{
    printf("BENCH %s cores=%u runs=%u cycles=%u hz=%u %s\n", BENCH_NAME, cores,
           runs, cycles, (uint32_t)SYS_CLK_HZ, ok ? "valid" : "INVALID");
    putchar(4);                          /* end of output, for the testbench */
}
