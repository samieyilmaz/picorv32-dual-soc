/* dualslide: the slideshow (fw/examples/slideshow/) split across the two
 * cores, so that reading the next piece of a frame off the SD card overlaps
 * drawing the previous piece on the display.
 *
 *   core 0  owns the UART and the SD card (SPI1, Pmod JB): f_mount, a scan of
 *           the root directory for img0.raw..img9.raw, then each present file
 *           read in chunks into shared buffers. It also prints everything.
 *   core 1  owns the display (JA.spi and JA.gpio, Pmod JA): st7789_init(),
 *           then takes the filled chunks in order and streams them to the
 *           panel with st7789_image_begin()/st7789_image_write().
 *
 * Both cores run this one image; core 0 enters at main(), core 1 at
 * core1_main() through ipc_setup().
 *
 * ---- who owns what ----------------------------------------------------------
 *
 *   UART, SPI1 (SD card), LEDs, switches... core 0   (not listed: stays core 0's)
 *   JA.spi, JA.gpio (display)                core 1   (the io_owner_t table below)
 *
 * A core that touches a peripheral it does not own gets a zero read, a
 * dropped write and a BUSFAULT record, so the split is also enforced: core 1
 * has no UART and cannot printf; it reports a problem by setting ds_c1_error
 * and writing a line into the log ring (ipc_log), and core 0 drains the ring
 * to the UART between its own steps.
 *
 * ---- the buffers and the hand-off ----------------------------------------------
 *
 * The mailbox RAM is 8 KB, of which the application gets the lower 4 KB
 * (.shared/.shared_bss; the upper 4 KB is the IPC layer's message pool and
 * log ring). The 8 KB chunks of the single-core slideshow therefore cannot be
 * shared; this example uses K_NBUF = 3 buffers of K_BUF_BYTES = 1024:
 *
 *   - a multiple of 512 (one FAT sector): f_read() hands a run of whole,
 *     file-contiguous sectors straight to disk_read() and from there to
 *     sdspi_read_blocks()'s one CMD18/CMD12, so 1 KB is a two-sector
 *     multi-block read instead of two single-block ones (see the slideshow's
 *     header). 512 would never use that; 2 KB would leave too little of the
 *     4 KB for three buffers plus the objects below;
 *   - three, not two: with two buffers, one is being filled and one drawn,
 *     and the cores run in lock step (each waits for the other to return the
 *     buffer it just handed over, so any jitter on one side stalls the
 *     other). The third gives the slower side a buffer to start on while
 *     the faster side's last one is still in transit; more than three buys
 *     nothing once either side is the bottleneck.
 *   - 3 * 1 KB = 3 KB, plus the two queues' storage (a few dozen bytes),
 *     the frame semaphore, one error word and the SDK's own ipc_core1_fn,
 *     leaves close to 1 KB free of the lower 4 KB; the linker script asserts
 *     it all ends by 0x60001000.
 *
 * Which of the SD card (SPI1 at its own rate) and the display (SPI at
 * SPI_DIV_VAL) is the slower side was not measured when this was written;
 * the per-frame time core 0 prints is how to find out.
 *
 * Ownership of a buffer moves with a hand-off, never shared at the same
 * time, so the buffer contents need no lock:
 *
 *   ds_free  queue of buffer indices (1 word), core 1 -> core 0: "this one is
 *            empty again". Initially holds 0, 1, 2.
 *   ds_full  queue of chunk descriptors {buffer, length, flags} (3 words),
 *            core 0 -> core 1: "this one is filled, draw it". Delivered in
 *            order, so frames and their chunks cannot be reordered.
 *   ds_frame_done  semaphore core 1 posts after it has drawn a frame's last
 *            chunk, so core 0 can time the frame and pace the next one.
 *
 * The producer of a hand-off never touches the buffer after pushing its
 * index: core 0 takes an index from ds_free, fills that buffer, then pushes
 * it to ds_full; core 1 pops it from ds_full, draws it, then pushes the index
 * to ds_free. The queues themselves take the SDK's internal lock on every
 * operation (queue_t's push/pop are two-writer objects by design), and their
 * writes land before the counter that publishes them (ipc.h), which is the
 * ordering the buffer data relies on: the data written into a buffer before
 * the descriptor is pushed is visible to the core that pops the descriptor.
 * Depth 4 for both queues is more than the 3 buffers that exist, so a push
 * never finds the queue full. No mutex_t: there is no data with two writers
 * outside the queues' own locking.
 *
 * Core 0 initialises the queues, the semaphore and the log ring before
 * ipc_setup() starts core 1; core 1's start-up never touches .shared or
 * .shared_bss, so they hold what core 0 left. Every other global in this file
 * is private to its core (the same address, two separate RAMs): the display
 * driver's state lives on core 1, FatFs's on core 0.
 *
 * ---- the synthetic variant ------------------------------------------------------
 *
 * Built with -DDUALSLIDE_SYNTH (the dualslide_synth image), core 0 makes
 * up the frames from a known byte pattern instead of reading FatFs, with no
 * delay between them and a small fixed frame size and count, and core 1
 * skips st7789_init()'s 1.7 s of reset delays. Everything else, the whole
 * buffer/hand-off path above, is the same code: ds_frame() is the one loop,
 * given a "fill this buffer" function that is f_read() in the real build and
 * the pattern in the synthetic one. sim/tb_dual.v (make simdual, +MODE=4)
 * captures the bytes core 1 shifts out of the JA SPI and checks them against
 * the same pattern, repeated there as ds_pattern(): a change here needs the
 * same change in the testbench. There is no SD card in simulation.
 */

#include "picorv_soc.h"
#include "ipc.h"
#include "clock.h"
#include "spi.h"
#include "uart.h"
#include "st7789.h"

#ifndef DUALSLIDE_SYNTH
#include "ff.h"
#include "sdspi.h"
#endif

#define K_NBUF           3u
#define K_BUF_BYTES      1024u              /* a multiple of 512 -- see the file header */
#define K_QUEUE_DEPTH    4u                 /* a power of two >= K_NBUF: never full */

#define K_IMAGE_BYTES    (240u * 240u * 2u) /* 115200, st7789.h's raw image format */
#define K_NUM_SLOTS      10u                /* img0.raw .. img9.raw */

#ifndef K_FRAME_DELAY_MS
#define K_FRAME_DELAY_MS 2000u              /* the test image sets it to 0 */
#endif

/* Synthetic variant: 5000 bytes is four whole buffers and a 904-byte tail, so
 * a full and a partial last chunk both go through the path, and a frame has
 * more chunks (5) than there are buffers (3): buffers are reused WITHIN a
 * frame, which is where a buffer handed over or returned too early would
 * corrupt the stream (a frame of 3 chunks or fewer never reuses one, since
 * core 0 waits for the frame to finish). Four frames: 20 chunks. */
#ifdef DUALSLIDE_SYNTH
#undef  K_FRAME_DELAY_MS
#define K_FRAME_DELAY_MS 0u
#define K_SYNTH_FRAME_BYTES 5000u
#define K_SYNTH_FRAMES      4u
#endif

/* Core 0 gives up on core 1 after this long without a buffer coming back or
 * a frame finishing. The first frame includes core 1's st7789_init() (about
 * 1.7 s), so it must be much larger than that; core 1 uses it the other way
 * round (no chunk for this long: the SD card side is stuck or finished). */
#define K_HANDOFF_TIMEOUT_MS 10000u
#define K_POLL_MS            50u            /* how often a waiting core 0 drains the log ring */

/* Chunk descriptor flags. */
#define F_START 1u                          /* first chunk of a frame: st7789_image_begin() first */
#define F_LAST  2u                          /* last chunk of a frame: post ds_frame_done after it */

/* ds_c1_error values (set by core 1 only, never cleared). */
#define E_BAD_CHUNK   1u                    /* a descriptor named a buffer or length that cannot exist */
#define E_FREE_FULL   2u                    /* could not return a buffer to ds_free */

/* The synthetic variant slows the display's clock (~2.8 MHz) so that the
 * display, not core 0's pattern generator, is the slower side on the even
 * frames -- see synth_fill(). The real build uses the slideshow's 20 MHz. */
#ifndef SPI_DIV_VAL
#ifdef DUALSLIDE_SYNTH
#define SPI_DIV_VAL 8u
#else
#define SPI_DIV_VAL CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 20000000u)
#endif
#endif

typedef struct {
    uint32_t buf;      /* buffer index, 0..K_NBUF-1 */
    uint32_t len;      /* valid bytes, 0..K_BUF_BYTES (0 only on the closing chunk of a failed frame) */
    uint32_t flags;    /* F_START | F_LAST */
} chunk_t;

/* ---- shared (mailbox RAM, lower 4 KB) ------------------------------------------ */

__SHARED_BSS uint8_t           ds_buf[K_NBUF][K_BUF_BYTES] __attribute__((aligned(4)));
__SHARED_BSS queue_t           ds_free;
__SHARED_BSS uint32_t          ds_free_slots[K_QUEUE_DEPTH * 1u];
__SHARED_BSS queue_t           ds_full;
__SHARED_BSS uint32_t          ds_full_slots[K_QUEUE_DEPTH * 3u];
__SHARED_BSS semaphore_t       ds_frame_done;
__SHARED_BSS volatile uint32_t ds_c1_error;      /* core 1's, read by core 0 */

/* ---- profiling (the dualslide_prof image only) ---------------------------------
 * Where a frame's time goes, per side, to see which side limits the pipeline
 * and how much is overhead. Core 1 accumulates (cumulative, never reset) the
 * cycles it spends drawing and waiting for the next chunk in the MIDDLE of a
 * frame; core 0 takes the difference over one frame, so no counter is written
 * by both cores. The wait for a frame's FIRST chunk is left out on purpose: it
 * spans the pause between frames and would swamp everything. A cycle counter
 * read costs a few instructions per chunk, nothing next to a chunk. */
#ifdef DUALSLIDE_PROFILE
__SHARED_BSS volatile uint32_t pf_c1_draw;       /* core 1: st7789_image_begin/write */
__SHARED_BSS volatile uint32_t pf_c1_wait;       /* core 1: queue_pop(ds_full), mid-frame */
__SHARED_BSS volatile uint32_t pf_c1_chunks;
static uint32_t pf_read, pf_wfree, pf_wdone, pf_submit;   /* core 0's, per frame */
#define PF_T(v)        uint32_t v = __picorv32_rdcycle()
#define PF_ADD(acc, v) ((acc) += __picorv32_rdcycle() - (v))
#else
#define PF_T(v)        ((void)0)
#define PF_ADD(acc, v) ((void)0)
#endif

/* ---- core 1: the display --------------------------------------------------------- */

/* Core 1 has no UART: a line into the log ring, which core 0 prints. */
static void c1_log(const char *s)
{
    while (*s)
        ipc_log(*s++);
}

static void c1_fail(uint32_t code, const char *msg)
{
    if (ds_c1_error == 0)
        ds_c1_error = code;
    c1_log(msg);
}

static void core1_main(void)
{

    /* The display's SPI is core 1's: its mode and divider are set here, and
     * the reset-and-configure sequence of st7789_init() runs here, while
     * core 0 is busy mounting the card. */
    spi_init(JA.spi, SPI_DIV_VAL, SPI_MODE3);
#ifndef DUALSLIDE_SYNTH
    st7789_init();
#endif

    int starved = 0;
#ifdef DUALSLIDE_PROFILE
    int pf_first = 1;                   /* the next pop waits for a frame's first chunk */
#endif
    for (;;) {
        chunk_t c;
        PF_T(pf_t0);
        if (queue_pop(&ds_full, &c, IPC_MS(K_HANDOFF_TIMEOUT_MS)) != IPC_OK) {
            if (!starved) {
                starved = 1;
                c1_log("dualslide: core 1: no data for 10 s\n");
            }
            continue;
        }
        starved = 0;
#ifdef DUALSLIDE_PROFILE
        PF_T(pf_t1);
        if (!pf_first)
            pf_c1_wait += pf_t1 - pf_t0;
#endif

        if (c.buf >= K_NBUF || c.len > K_BUF_BYTES) {
            /* Not a buffer index: there is nothing valid to give back. */
            c1_fail(E_BAD_CHUNK, "dualslide: core 1: bad chunk\n");
            continue;
        }

        if (c.flags & F_START)
            st7789_image_begin();
        if (c.len)
            st7789_image_write(ds_buf[c.buf], c.len);
#ifdef DUALSLIDE_PROFILE
        /* Before the hand-back and the frame-done post, so that when core 0 sees
         * the frame end, the last chunk is already in the counters. */
        PF_ADD(pf_c1_draw, pf_t1);
        pf_c1_chunks++;
        pf_first = (c.flags & F_LAST) ? 1 : 0;
#endif

        /* Hand the buffer back; from here core 0 owns it. */
        uint32_t idx = c.buf;
        if (queue_try_push(&ds_free, &idx) != IPC_OK)
            c1_fail(E_FREE_FULL, "dualslide: core 1: free queue full\n");

        if (c.flags & F_LAST)
            sem_post(&ds_frame_done);
    }
}

/* ---- core 0: UART, SD card -------------------------------------------------------- */

/* Prints the lines core 1 left in the log ring. Returns core 1's error
 * word (0 = none). Called from every wait below so a core 1 problem shows
 * up promptly instead of after the wait times out. */
static uint32_t poll_core1(void)
{
    ipc_log_drain();
    return ds_c1_error;
}

static void halt(const char *msg)
{
    uart_puts(msg);
    uart_puts("dualslide: halted\n");
    for (;;)
        poll_core1();
}

/* An empty buffer from core 1, waiting up to K_HANDOFF_TIMEOUT_MS and
 * draining the log ring meanwhile. */
static uint32_t acquire_buffer(void)
{
    deadline_t d = deadline_start(K_HANDOFF_TIMEOUT_MS);
    uint32_t idx;
    for (;;) {
        if (queue_pop(&ds_free, &idx, IPC_MS(K_POLL_MS)) == IPC_OK)
            return idx;
        poll_core1();
        if (deadline_expired(d))
            halt("dualslide: core 1 returned no buffer in time\n");
    }
}

static void submit_chunk(uint32_t buf, uint32_t len, uint32_t flags)
{
    chunk_t c = { buf, len, flags };
    /* After this the buffer is core 1's. */
    if (queue_push(&ds_full, &c, IPC_MS(K_HANDOFF_TIMEOUT_MS)) != IPC_OK)
        halt("dualslide: chunk queue stuck\n");
}

static void wait_frame_done(void)
{
    deadline_t d = deadline_start(K_HANDOFF_TIMEOUT_MS);
    for (;;) {
        if (sem_wait(&ds_frame_done, IPC_MS(K_POLL_MS)) == IPC_OK)
            return;
        poll_core1();
        if (deadline_expired(d))
            halt("dualslide: core 1 did not finish the frame in time\n");
    }
}

static void delay_ms_draining(uint32_t ms)
{
    deadline_t d = deadline_start(ms);
    while (!deadline_expired(d))
        poll_core1();
}

/* Where a chunk's bytes come from: the SD card (f_read) or the pattern.
 * Returns 0 and the byte count in *got, or nonzero on failure. */
typedef int (*fill_fn)(void *ctx, uint8_t *dst, uint32_t want, uint32_t *got);

/* One frame of `total` bytes through the hand-off path: acquire an empty
 * buffer, fill it, hand it to core 1, repeat; the last chunk (or, if the
 * source failed, an empty closing chunk) carries F_LAST. Returns 0 if the
 * source delivered every byte. */
static int ds_frame(uint32_t total, fill_fn fill, void *ctx)
{
    uint32_t left = total;
    uint32_t flags = F_START;
    int rc = 0;

    while (left > 0) {
        PF_T(pf_a);
        uint32_t buf = acquire_buffer();
        PF_ADD(pf_wfree, pf_a);
        uint32_t want = (left < K_BUF_BYTES) ? left : K_BUF_BYTES;
        uint32_t got = 0;

        PF_T(pf_r);
        int frc = fill(ctx, ds_buf[buf], want, &got);
        PF_ADD(pf_read, pf_r);
        if (frc != 0 || got == 0) {
            /* The frame cannot be completed: close it with an empty chunk
             * so core 1 and the semaphore stay in step. */
            submit_chunk(buf, 0, flags | F_LAST);
            rc = -1;
            goto done;
        }
        left -= got;
        ipc_barrier();      /* the bytes before the descriptor that publishes them */
        PF_T(pf_s);
        submit_chunk(buf, got, flags | (left == 0 ? F_LAST : 0u));
        PF_ADD(pf_submit, pf_s);
        flags = 0;
    }
done:
    {
        PF_T(pf_d);
        wait_frame_done();
        PF_ADD(pf_wdone, pf_d);
    }
    return rc;
}

static uint32_t cycles_to_ms(uint32_t cycles)
{
    return cycles / (SYS_CLK_HZ / 1000u);
}

static void report_frame(const char *name, uint32_t cycles, int rc)
{
    uart_puts("dualslide: ");
    uart_puts(name);
    uart_puts(": ");
    uart_putdec(cycles_to_ms(cycles));
    uart_puts(rc ? " ms (source failed, frame cut short)\n" : " ms\n");
}

#ifdef DUALSLIDE_PROFILE
/* Milliseconds with one decimal, from cycles. */
static void put_tenths(uint32_t cycles)
{
    uint32_t t = cycles / (SYS_CLK_HZ / 10000u);
    uart_putdec(t / 10u);
    uart_putc('.');
    uart_putdec(t % 10u);
}

/* One line per frame: core 0's time split into f_read, waiting for a free
 * buffer, the hand-off push, waiting for the frame's end and the rest; core 1's
 * into drawing and waiting for data mid-frame. A side that never waits is the
 * one that limits the pipeline; the other's wait is its slack. */
static void report_profile(const char *name, uint32_t total,
                           uint32_t c1_draw, uint32_t c1_wait, uint32_t chunks)
{
    uint32_t known = pf_read + pf_wfree + pf_wdone + pf_submit;
    uart_puts("profile: ");   uart_puts(name);
    uart_puts(" c0: read ");   put_tenths(pf_read);
    uart_puts(" wfree ");      put_tenths(pf_wfree);
    uart_puts(" wdone ");      put_tenths(pf_wdone);
    uart_puts(" submit ");     put_tenths(pf_submit);
    uart_puts(" other ");      put_tenths(total - known);
    uart_puts(" | c1: draw "); put_tenths(c1_draw);
    uart_puts(" wdata ");      put_tenths(c1_wait);
    uart_puts(" chunks ");     uart_putdec(chunks);
    uart_puts("\n");
}
#endif

static void core0_setup_ipc(void)
{
    queue_init(&ds_free, ds_free_slots, K_QUEUE_DEPTH, 1u);
    queue_init(&ds_full, ds_full_slots, K_QUEUE_DEPTH, 3u);
    sem_init(&ds_frame_done, 0);
    ds_c1_error = 0;
    ring_init(IPC_RING);
    for (uint32_t i = 0; i < K_NBUF; i++)
        queue_try_push(&ds_free, &i);

    /* The display's two blocks are core 1's; everything else is core 0's. */
    static const io_owner_t owners[] = {
        { DEV_SPI, CORE1 }, { DEV_JA_GPIO, CORE1 },
    };
    if (ipc_setup(owners, 2, core1_main) != IPC_OK)
        halt("dualslide: ipc_setup failed (core 1 did not start)\n");
}

#ifdef DUALSLIDE_SYNTH

/* The pattern both this fill function and the testbench compute: the byte at
 * offset o of frame f. o*31 repeats every 256 bytes, so the (o >> 8) term
 * keeps 256-byte blocks apart (a chunk replaced by another would otherwise
 * go unnoticed) and f*53 keeps the frames apart. */
static uint8_t ds_pattern(uint32_t f, uint32_t o)
{
    return (uint8_t)(f * 53u + o * 31u + (o >> 8) * 17u + 1u);
}

/* Two speeds of "SD card", to exercise both regimes the real example can be
 * in. Even frames fill a buffer far faster than the display can drain one
 * (the display is the bottleneck: core 0 runs ahead and waits for buffers to
 * come back, which is where a buffer returned too early would be refilled
 * while still being drawn). Odd frames spin per byte so the fill is slower
 * than the display (the card is the bottleneck: core 1 waits for chunks,
 * which is where a chunk handed over before it was filled would be drawn
 * stale). The pattern is the same either way. */
#define K_SYNTH_SLOW_SPIN 24u

typedef struct { uint32_t frame, off; } synth_ctx_t;

static int synth_fill(void *ctx, uint8_t *dst, uint32_t want, uint32_t *got)
{
    synth_ctx_t *s = ctx;
    for (uint32_t i = 0; i < want; i++) {
        dst[i] = ds_pattern(s->frame, s->off + i);
        if (s->frame & 1u) {
            for (volatile uint32_t k = 0; k < K_SYNTH_SLOW_SPIN; k++)
                ;
        }
    }
    s->off += want;
    *got = want;
    return 0;
}

int main(void)
{
    uart_init();
    uart_puts("dualslide (synthetic): start\n");
    core0_setup_ipc();

    for (uint32_t f = 0; f < K_SYNTH_FRAMES; f++) {
        synth_ctx_t ctx = { f, 0 };
        uint32_t t0 = __picorv32_rdcycle();
        int rc = ds_frame(K_SYNTH_FRAME_BYTES, synth_fill, &ctx);
        report_frame("SYNTH", __picorv32_rdcycle() - t0, rc);
        if (rc || poll_core1()) {
            GPIO->OUT = 0xE001u;
            for (;;)
                ;
        }
        delay_ms_draining(K_FRAME_DELAY_MS);
    }

    /* Verdict for the testbench: every frame went through and core 1 never
     * reported a problem. What went out on the wire is checked from outside. */
    GPIO->OUT = 0x600Du;
    for (;;)
        poll_core1();
}

#else  /* the real thing: FatFs and the SD card */

static FATFS s_fs;
static FIL   s_file;
static int   s_have[K_NUM_SLOTS];

static const char *fresult_str(FRESULT r)
{
    static const char *const names[] = {
        "OK", "DISK_ERR", "INT_ERR", "NOT_READY", "NO_FILE", "NO_PATH",
        "INVALID_NAME", "DENIED", "EXIST", "INVALID_OBJECT",
        "WRITE_PROTECTED", "INVALID_DRIVE", "NOT_ENABLED", "NO_FILESYSTEM",
        "MKFS_ABORTED", "TIMEOUT", "LOCKED", "NOT_ENOUGH_CORE",
        "TOO_MANY_OPEN_FILES", "INVALID_PARAMETER",
    };
    return ((unsigned)r < sizeof(names) / sizeof(names[0])) ? names[r] : "?";
}

/* Prints "<what>: <FRESULT name>" and, on failure, parks forever. */
static void check(const char *what, FRESULT r)
{
    uart_puts("dualslide: ");
    uart_puts(what);
    uart_puts(": ");
    uart_puts(fresult_str(r));
    uart_putc('\n');

    if (r != FR_OK)
        halt("");
}

/* "IMGn.RAW" (n = one digit) -> n, else -1. FatFs returns the uppercased
 * 8.3 short name (FF_USE_LFN=0), which this fits without truncation. */
static int match_image_name(const char *name)
{
    static const char prefix[] = "IMG";
    static const char suffix[] = ".RAW";

    for (int i = 0; i < 3; i++) {
        if (name[i] != prefix[i])
            return -1;
    }
    if (name[3] < '0' || name[3] > '9')
        return -1;
    for (int i = 0; i < 4; i++) {
        if (name[4 + i] != suffix[i])
            return -1;
    }
    return (name[8] == '\0') ? (name[3] - '0') : -1;
}

static void scan_root(void)
{
    DIR dir;
    FILINFO info;

    uart_puts("dualslide: scanning root directory...\n");
    check("f_opendir", f_opendir(&dir, "/"));

    for (;;) {
        FRESULT r = f_readdir(&dir, &info);
        if (r != FR_OK) {
            check("f_readdir", r);
            break;
        }
        if (info.fname[0] == '\0')
            break;

        int slot = match_image_name(info.fname);
        if (slot >= 0) {
            s_have[slot] = 1;
            uart_puts("  found ");
            uart_puts(info.fname);
            uart_putc('\n');
        }
    }

    check("f_closedir", f_closedir(&dir));
}

static int sd_fill(void *ctx, uint8_t *dst, uint32_t want, uint32_t *got)
{
    (void)ctx;
    UINT n = 0;
    FRESULT r = f_read(&s_file, dst, want, &n);
    *got = n;
    return (r == FR_OK) ? 0 : -1;
}

static void show_image(unsigned slot)
{
    char name[9] = "IMG0.RAW";
    name[3] = (char)('0' + slot);

    FRESULT r = f_open(&s_file, name, FA_READ);
    if (r != FR_OK) {
        uart_puts("dualslide: f_open ");
        uart_puts(name);
        uart_puts(": ");
        uart_puts(fresult_str(r));
        uart_putc('\n');
        return;
    }

    uint32_t size = (uint32_t)f_size(&s_file);
    if (size != K_IMAGE_BYTES) {
        uart_puts("dualslide: ");
        uart_puts(name);
        uart_puts(": size is not 240x240 RGB565 (115200 bytes) -- drawing it anyway\n");
    }

#ifdef DUALSLIDE_PROFILE
    uint32_t s_draw = pf_c1_draw, s_wait = pf_c1_wait, s_chunks = pf_c1_chunks;
    pf_read = pf_wfree = pf_wdone = pf_submit = 0;
#endif
    uint32_t t0 = __picorv32_rdcycle();
    int rc = ds_frame(size, sd_fill, 0);
    uint32_t cyc = __picorv32_rdcycle() - t0;
    report_frame(name, cyc, rc);
#ifdef DUALSLIDE_PROFILE
    report_profile(name, cyc, pf_c1_draw - s_draw, pf_c1_wait - s_wait, pf_c1_chunks - s_chunks);
#endif

    f_close(&s_file);

    /* The 2 s pause that follows must not leave the card selected with a
     * read open: close the stream sdspi_read_blocks() keeps open between
     * sequential reads (fw/devices/sdspi/sdspi.h). */
    sdspi_stream_end();
}

int main(void)
{
    uart_init();
    uart_puts("dualslide: core 0 reads the SD card, core 1 draws\n");

    /* Core 1 starts here and runs st7789_init() while core 0 mounts. */
    core0_setup_ipc();

    uart_puts("dualslide: mounting SD card...\n");
    check("f_mount", f_mount(&s_fs, "", 1));
    scan_root();

    int any = 0;
    for (unsigned i = 0; i < K_NUM_SLOTS; i++)
        any |= s_have[i];
    if (!any)
        halt("dualslide: no img0.raw..img9.raw found on the card\n");

    uart_puts("dualslide: starting\n");
    uint32_t reported = 0;
    for (;;) {
        for (unsigned slot = 0; slot < K_NUM_SLOTS; slot++) {
            if (!s_have[slot])
                continue;
            show_image(slot);
            if (poll_core1() && !reported) {
                reported = 1;
                uart_puts("dualslide: core 1 reported error ");
                uart_putdec(ds_c1_error);
                uart_putc('\n');
            }
            delay_ms_draining(K_FRAME_DELAY_MS);
        }
    }
}

#endif
