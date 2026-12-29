/* Dhrystone 2.1 port: ../vendor/dhrystone is unmodified and asks its
 * surroundings for four things, answered here: how many runs (scanf), the time
 * (cycles), memory for two records, and output. Its main() is dhry_main().
 *
 * On two PicoRV32s each core runs its own copy in its own RAM; both start
 * together and the time is the slower one's. */

#include "bench.h"
#include "hal/uart/uart.h"

void dhry_main(void);
extern long Begin_Time, End_Time;
extern int  Int_Glob, Bool_Glob, Arr_1_Glob[50], Arr_2_Glob[50][50];
extern char Ch_1_Glob, Ch_2_Glob;

#if BENCH_CORES > 1
#include "hal/ipc/ipc.h"

/* fifo_recv() does not wait by itself */
static uint32_t next_word(void)
{
    while (!fifo_has_data()) ;
    return fifo_recv();
}
static __SHARED_BSS volatile uint32_t c1_cycles, c1_ok, at_start[2];
#endif

int scanf(const char *f, int *n) { (void)f; *n = ITERATIONS; return 1; }

char *malloc(unsigned n)
{
    static uint32_t pool[32];
    static unsigned used;
    char *p = (char *)&pool[used];
    used += (n + 3) / 4;
    return p;
}

long time(long *t)
{
    (void)t;
#if BENCH_CORES > 1
    static int started;                  /* first call: wait for the other core */
    if (!started) {
        started = 1;
        at_start[core_id()] = 1;
        while (!at_start[!core_id()]) ;
    }
#endif
    return (long)bench_cycles();
}

/* the values the program itself lists as "should be" */
static int right(void)
{
    return Int_Glob == 5 && Bool_Glob == 1 && Ch_1_Glob == 'A' && Ch_2_Glob == 'B' &&
           Arr_1_Glob[8] == 7 && Arr_2_Glob[8][7] == ITERATIONS + 10;
}

#if BENCH_CORES > 1
static void core1_main(void)
{
    bench_init();
    dhry_main();
    c1_cycles = (uint32_t)(End_Time - Begin_Time);
    c1_ok     = (uint32_t)right();
    ipc_barrier();
    fifo_send(1);
    for (;;) ;
}
#endif

int main(void)
{
    uart_init();
    bench_init();
#if BENCH_CORES > 1
    if (core1_start(core1_main) != IPC_OK) printf("core 1 did not start\n");
#endif
    dhry_main();
    uint32_t cycles = (uint32_t)(End_Time - Begin_Time);
    int ok = right();
#if BENCH_CORES > 1
    next_word();
    ipc_barrier();
    if (c1_cycles > cycles) cycles = c1_cycles;
    ok &= (int)c1_ok;
#endif
    bench_result(BENCH_CORES, (uint32_t)ITERATIONS * BENCH_CORES, cycles, ok);
    for (;;) ;
}
