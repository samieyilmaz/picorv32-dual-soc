/* CoreMark port: timing, seeds and the second core.
 *
 * Each PicoRV32 has its own RAM at the same addresses, so core 1 cannot work on
 * a context that main() prepared on core 0's stack. It prepares an identical
 * one of its own before the clock starts (same seeds, same sizes), and only the
 * iteration count and the resulting CRCs cross the mailbox RAM. main() checks
 * core 1's CRCs like core 0's. */

#include "coremark.h"
#include "bench.h"
#include "hal/uart/uart.h"

volatile ee_s32 seed1_volatile = 0;      /* the performance run's seeds */
volatile ee_s32 seed2_volatile = 0;
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;   /* 0: at least 10 s */
volatile ee_s32 seed5_volatile = 0;

ee_u32 default_num_contexts = MULTITHREAD;

static CORE_TICKS t0, t1;
void       start_time(void) { t0 = bench_cycles(); }
void       stop_time(void)  { t1 = bench_cycles(); }
CORE_TICKS get_time(void)   { return t1 - t0; }
secs_ret   time_in_secs(CORE_TICKS t) { return t / SYS_CLK_HZ; }

static ee_u32 total_runs;

#if MULTITHREAD > 1
#include "hal/ipc/ipc.h"

/* fifo_recv() does not wait by itself */
static uint32_t next_word(void)
{
    while (!fifo_has_data()) ;
    return fifo_recv();
}

static __SHARED_BSS volatile ee_u32 c1_iterations, c1_execs, c1_crcs[4];

void *iterate(void *pres);

static void core1_main(void)
{
    static ee_u8 mem[TOTAL_DATA_SIZE] __attribute__((aligned(4)));
    static core_results r;

    bench_init();
    r.seed1 = (ee_s16)seed1_volatile;
    r.seed2 = (ee_s16)seed2_volatile;
    r.seed3 = (ee_s16)seed3_volatile;
    r.datasize = TOTAL_DATA_SIZE / NUM_ALGORITHMS;
    for (int i = 0; i < NUM_ALGORITHMS; i++)
        r.memblock[i + 1] = mem + r.datasize * i;
    r.list = core_list_init(r.datasize, r.memblock[1], r.seed1);
    core_init_matrix(r.datasize, r.memblock[2],
                     (ee_s32)r.seed1 | (((ee_s32)r.seed2) << 16), &r.mat);
    core_init_state(r.datasize, r.seed1, r.memblock[3]);
    fifo_send(1);                        /* ready */

    for (;;) {
        next_word();                     /* go */
        r.iterations = c1_iterations;
        r.execs      = c1_execs;
        iterate(&r);
        c1_crcs[0] = r.crc;
        c1_crcs[1] = r.crclist;
        c1_crcs[2] = r.crcmatrix;
        c1_crcs[3] = r.crcstate;
        ipc_barrier();
        fifo_send(2);                    /* done */
    }
}

static core_results *ctx0;

ee_u8 core_start_parallel(core_results *res)
{
    if (!ctx0) { ctx0 = res; return 0; } /* core 0's own: runs once core 1 does */
    c1_iterations = res->iterations;
    c1_execs      = res->execs;
    ipc_barrier();
    fifo_send(1);
    return 0;
}

ee_u8 core_stop_parallel(core_results *res)
{
    if (res == ctx0) { iterate(res); return 0; }
    next_word();
    ipc_barrier();
    res->crc       = (ee_u16)c1_crcs[0];
    res->crclist   = (ee_u16)c1_crcs[1];
    res->crcmatrix = (ee_u16)c1_crcs[2];
    res->crcstate  = (ee_u16)c1_crcs[3];
    ctx0 = 0;
    return 0;
}
#endif

void portable_init(core_portable *p, int *argc, char *argv[])
{
    (void)argc; (void)argv;
    uart_init();
    bench_init();
    p->portable_id = 1;
#if MULTITHREAD > 1
    if (core1_start(core1_main) != IPC_OK || next_word() != 1)
        printf("core 1 did not start\n");
#endif
}

void portable_fini(core_portable *p)
{
    /* main() keeps the iteration count and its verdict to itself, but p is the
     * last member of its first core_results. */
    core_results *r = (core_results *)((char *)p - offsetof(core_results, port));
    int ok = 1;
    for (unsigned i = 0; i < MULTITHREAD; i++) ok &= r[i].err == 0;
    total_runs = r->iterations * MULTITHREAD;
    p->portable_id = 0;
    bench_result(MULTITHREAD, total_runs, get_time(), ok);
}
