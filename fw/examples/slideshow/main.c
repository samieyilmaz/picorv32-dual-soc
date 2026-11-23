/* slideshow: FatFs (fw/devices/vendor/fatfs/) reads img0.raw..img9.raw off
 * a FAT32 SD card over SPI1 (Pmod JB, fw/devices/sdspi/sdspi.h) and puts each
 * on the ST7789 panel on SPI (Pmod JA, fw/devices/st7789/st7789.h) -- two
 * independent SPI buses and drivers, tied together only by this example.
 *
 * Each frame is exactly 240*240*2 = 115200 bytes (raw RGB565, row-major,
 * big-endian per pixel -- st7789_draw_image()'s expected format), too big for
 * either BRAM region on this SoC, so it is never held in memory at all: one
 * f_read() of the whole file into SDSPI_DISPLAY_SINK makes the SD driver move
 * every block from the card to the display's SPI FIFO by DMA (fw/sdk/hal/dma/dma.h),
 * with the panel kept selected for data around it (st7789_stream_begin/end).
 * Reading and drawing are one overlapped pass on one core, the CPU only
 * handling each block's token and CRC while a DMA channel does the data:
 * 39 ms a frame, the core ~6% busy (an earlier two-core version of this
 * program, one core reading the card and the other drawing, took 45 ms).
 * docs/dma-design.md has the path and its cautions.
 *
 * Why a sink pointer works: FatFs's f_read() hands a run of file-contiguous
 * whole sectors straight to disk_read() (fw/devices/sdspi/diskio.c) with the
 * caller's pointer advanced by the sector size, never reading through it, and
 * disk_read() forwards the run to sdspi_read_blocks()'s CMD18 multi-block read,
 * one command for the run, the stream kept open across runs (sdspi_stream_end()
 * closes it, see sdspi.h). Which is also why the image must be a whole number of
 * sectors read from offset 0 -- an unaligned head or tail FatFs would copy out of
 * its own window through the pointer; show_image() skips a file that is not.
 */

#include "picorv_soc/picorv_soc.h"
#include "hal/clock/clock.h"
#include "hal/spi/spi.h"
#include "hal/uart/uart.h"
#include "st7789.h"
#include "ff.h"
#include "sdspi.h"

#define K_IMAGE_BYTES    (240u * 240u * 2u) /* 115200, matches st7789.h's raw image format */
#define K_NUM_SLOTS      10u                /* img0.raw .. img9.raw */
#define K_FRAME_DELAY_MS 2000u

/* Same choice and reasoning as fw/examples/st7789/main.c's own
 * SPI_DIV_VAL -- unrelated to SPI1's own divider, which sdspi_init()
 * (fw/devices/sdspi/sdspi.c) manages entirely on its own for the SD
 * card. */
#ifndef SPI_DIV_VAL
#define SPI_DIV_VAL CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 20000000u)
#endif

static FATFS   s_fs;
static FIL     s_file;
static int     s_have[K_NUM_SLOTS];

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

/* Prints "<what>: <FRESULT name>" and, on failure, parks forever -- every
 * step below depends on the one before it having actually worked. */
static void check(const char *what, FRESULT r)
{
    uart_puts("slideshow: ");
    uart_puts(what);
    uart_puts(": ");
    uart_puts(fresult_str(r));
    uart_putc('\n');

    if (r != FR_OK) {
        uart_puts("slideshow: halted\n");
        for (;;) {
            /* park */
        }
    }
}

static void delay_ms(uint32_t ms)
{
    uint32_t cycles = ms * (SYS_CLK_HZ / 1000u);
    uint32_t start  = __picorv32_rdcycle();

    while ((__picorv32_rdcycle() - start) < cycles) {
        /* busy wait */
    }
}

/* Checks whether name matches "IMGn.RAW" (n = a single decimal digit),
 * returning the digit (0-9) or -1 if it doesn't match. FatFs returns
 * FAT's own uppercased 8.3 short name here (FF_USE_LFN=0), and "IMGn.RAW"
 * fits within 8.3 without truncation either way -- a plain, fixed-
 * position character check, no memcmp()/strlen() needed. */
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

/* Walks the root directory once at startup, noting which of
 * img0.raw..img9.raw are actually present -- the slideshow loop then
 * only ever tries names already known to exist. */
static void scan_root(void)
{
    DIR dir;
    FILINFO info;

    uart_puts("slideshow: scanning root directory...\n");
    check("f_opendir", f_opendir(&dir, "/"));

    for (;;) {
        /* Not routed through check() on success -- that would print one
         * line per directory entry instead of once for the whole scan. */
        FRESULT r = f_readdir(&dir, &info);
        if (r != FR_OK) {
            check("f_readdir", r);
            break;
        }
        if (info.fname[0] == '\0')
            break;  /* end of directory */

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

/* Shows one image file: f_open, the panel's address window, then one f_read()
 * into SDSPI_DISPLAY_SINK with the panel selected for data (see the file header).
 * Prints the frame time and how much of it the core spent waiting for the DMA
 * channel -- time it could have had for something else, see docs/dma-design.md. */
static void show_image(unsigned slot)
{
    char name[9] = "IMG0.RAW";
    name[3] = (char)('0' + slot);

    FRESULT r = f_open(&s_file, name, FA_READ);
    if (r != FR_OK) {
        uart_puts("slideshow: f_open ");
        uart_puts(name);
        uart_puts(": ");
        uart_puts(fresult_str(r));
        uart_putc('\n');
        return;
    }

    FSIZE_t size = f_size(&s_file);
    if (size != K_IMAGE_BYTES) {
        uart_puts("slideshow: ");
        uart_puts(name);
        uart_puts(": size is not 240x240 RGB565 (115200 bytes)\n");
    }
    if (size == 0u || (size & 511u) != 0u) {
        /* not whole sectors: the sink read cannot take it (see the file header) */
        uart_puts("slideshow: ");
        uart_puts(name);
        uart_puts(": not a whole number of 512-byte sectors -- skipped\n");
        f_close(&s_file);
        return;
    }

    /* The frame time, read plus draw (one pass), f_open and the pause between
     * frames left out. */
    uint32_t w0 = sdspi_dma_wait_cycles();
    uint32_t t0 = __picorv32_rdcycle();
    st7789_image_begin();
    UINT got = 0;
    st7789_stream_begin();
    (void)f_read(&s_file, SDSPI_DISPLAY_SINK, size, &got);
    st7789_stream_end();
    uint32_t cycles = __picorv32_rdcycle() - t0;
    uint32_t wait   = sdspi_dma_wait_cycles() - w0;

    uart_puts("slideshow: ");
    uart_puts(name);
    uart_puts(": ");
    uart_putdec(cycles / (SYS_CLK_HZ / 1000u));
    uart_puts(" ms (waiting for DMA ");
    uart_putdec(wait / (SYS_CLK_HZ / 1000u));
    uart_putc('.');
    uart_putdec((wait / (SYS_CLK_HZ / 10000u)) % 10u);
    uart_puts(" ms)\n");
    if (got != size)
        uart_puts("slideshow: short read\n");

    f_close(&s_file);

    /* The 2 s pause that follows must not leave the card selected with a
     * read open: close the stream sdspi_read_blocks() keeps open between
     * sequential reads (fw/devices/sdspi/sdspi.h). */
    sdspi_stream_end();
}

int main(void)
{
    uart_init();

    /* Display: JA.spi (Pmod JA). SD card: SPI1 (Pmod JB), entirely owned
     * by sdspi_init() inside f_mount() (fw/devices/sdspi/diskio.c) -- two
     * independent buses, neither touched directly by this file beyond
     * this one spi_init() call for the display's own mode/clock. */
    spi_init(JA.spi, SPI_DIV_VAL, SPI_MODE3);
    st7789_init();

    uart_puts("slideshow: mounting SD card...\n");
    check("f_mount", f_mount(&s_fs, "", 1));

    scan_root();

    int any = 0;
    for (unsigned i = 0; i < K_NUM_SLOTS; i++)
        any |= s_have[i];
    if (!any) {
        uart_puts("slideshow: no img0.raw..img9.raw found on the card -- halted\n");
        for (;;) {
            /* park */
        }
    }

    uart_puts("slideshow: starting\n");
    for (;;) {
        for (unsigned slot = 0; slot < K_NUM_SLOTS; slot++) {
            if (!s_have[slot])
                continue;
            show_image(slot);
            delay_ms(K_FRAME_DELAY_MS);
        }
    }
}
