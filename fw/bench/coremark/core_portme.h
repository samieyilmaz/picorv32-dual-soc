/* CoreMark port. The benchmark itself is ../vendor/coremark,
 * unmodified, as its rules ask. */
#ifndef CORE_PORTME_H
#define CORE_PORTME_H

#include <stddef.h>
#include <stdint.h>

#define HAS_FLOAT        0
#define HAS_TIME_H       0
#define USE_CLOCK        0
#define HAS_STDIO        0
#define HAS_PRINTF       1
#define MAIN_HAS_NOARGC  1
#define MAIN_HAS_NORETURN 0
#define SEED_METHOD      SEED_VOLATILE
#define MEM_METHOD       MEM_STACK
#define COMPILER_VERSION "GCC" __VERSION__
#define COMPILER_FLAGS   FLAGS_STR
#define MEM_LOCATION     "data in block RAM"
#ifndef MULTITHREAD
#define MULTITHREAD      1               /* 2: one context on each PicoRV32 */
#endif
#define PARALLEL_METHOD  "cores"

typedef int16_t  ee_s16;
typedef uint16_t ee_u16;
typedef int32_t  ee_s32;
typedef uint8_t  ee_u8;
typedef uint32_t ee_u32;
typedef uintptr_t ee_ptr_int;
typedef size_t   ee_size_t;
#define align_mem(x) (void *)(4 + (((ee_ptr_int)(x) - 1) & ~3u))

#define CORETIMETYPE ee_u32
typedef ee_u32 CORE_TICKS;

extern ee_u32 default_num_contexts;
typedef struct { ee_u8 portable_id; } core_portable;
void portable_init(core_portable *p, int *argc, char *argv[]);
void portable_fini(core_portable *p);

int printf(const char *fmt, ...);
#define ee_printf printf

#if !defined(PROFILE_RUN) && !defined(PERFORMANCE_RUN) && !defined(VALIDATION_RUN)
#define PERFORMANCE_RUN 1
#endif

#endif
