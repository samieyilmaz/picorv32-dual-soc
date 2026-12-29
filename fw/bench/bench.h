/* What the benchmark ports share. */
#ifndef BENCH_H
#define BENCH_H

#include "picorv_soc/picorv_soc.h"

/* Copies the measured code into RAM when the image was linked that way
 * (build.sh, "ram"). Once per core, before any of it runs. */
void bench_init(void);

/* One line per measurement, the same for every program: `runs`
 * in total over all cores, in `cycles` clocks. */
void bench_result(unsigned cores, uint32_t runs, uint32_t cycles, int ok);

int  printf(const char *fmt, ...);
static inline uint32_t bench_cycles(void) { return __picorv32_rdcycle(); }

#endif
