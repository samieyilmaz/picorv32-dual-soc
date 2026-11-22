/* slideshow: FatFs (fw/devices/vendor/fatfs/) reads img0.raw..img9.raw off
 * a FAT32 SD card over SPI1 (Pmod JB, fw/devices/sdspi/sdspi.h) and
 * streams each straight to the ST7789 panel on SPI (Pmod JA,
 * fw/devices/st7789/st7789.h) -- two independent SPI buses and drivers,
 * tied together only by this example.
 *
 * Each frame is exactly 240*240*2 = 115200 bytes (raw RGB565, row-major,
 * big-endian per pixel -- st7789_draw_image()'s expected format), but
 * neither BRAM region on this SoC (main 32 KB, heap 32 KB) is big
 * enough to hold one whole frame. So unlike an image small enough to sit
 * in flash and be handed to st7789_draw_image() directly, each frame
 * here is streamed straight from the SD card to the display in
 * K_CHUNK-byte pieces via st7789_image_begin()/st7789_image_write(),
 * never buffered whole.
 *
 * K_CHUNK is 16 FAT sectors, not 1: FatFs's f_read() hands a run of
 * file-contiguous sectors straight to disk_read() in one call whenever
 * the destination isn't its own internal window (see ff.c's direct-
 * transfer path), and disk_read() (fw/devices/sdspi/diskio.c) forwards
 * that whole run to sdspi_read_blocks()'s CMD18 multi-block read -- one
 * command per chunk instead of one per sector, with the stream kept open
 * across the sequential chunks of a frame (sdspi_stream_end() closes it,
 * see sdspi.h). Reading K_CHUNK=512 (the old size) never got to use any
 * of that, since a single-sector request is indistinguishable from
 * sdspi_read_block() either way.
 */

#include "picorv_soc.h"
#include "clock.h"
#include "spi.h"
#include "uart.h"
#include "st7789.h"
#include "ff.h"
#include "sdspi.h"

#define K_CHUNK          8192u              /* 16 FAT sectors -- see file header for why not 512 */
#define K_ROW_BYTES      (240u * 2u)        /* one display row, RGB565 -- st7789_image_write()'s
                                              * own sub-chunk size in show_image(), independent of
                                              * K_CHUNK: splitting an already-in-RAM K_CHUNK buffer
                                              * into row-sized display writes costs nothing (no SD
                                              * traffic involved), and keeps the draw visibly
                                              * progressing row by row instead of in K_CHUNK-sized
                                              * jumps. */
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
static uint8_t s_chunk[K_CHUNK];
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

/* Streams one image file straight to the display, K_CHUNK bytes at a
 * time off the SD card -- never buffered whole (see the file header for
 * why) -- and each of those K_CHUNK buffers on to the panel in
 * K_ROW_BYTES pieces, so the draw still visibly advances row by row even
 * though K_CHUNK itself spans many rows. */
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
        uart_puts(": size is not 240x240 RGB565 (115200 bytes) -- drawing it anyway\n");
    }

    /* The frame time, read plus draw, f_open and the pause between frames left
     * out: the same interval and the same line format fw/examples/dualslide/
     * prints, so the two programs' numbers can be compared directly (this one
     * reads and draws one after the other, the two-core one overlaps them). */
    uint32_t t0 = __picorv32_rdcycle();
    st7789_image_begin();
    while (size > 0) {
        UINT want = (size < K_CHUNK) ? (UINT)size : K_CHUNK;
        UINT got;
        if (f_read(&s_file, s_chunk, want, &got) != FR_OK || got == 0)
            break;
        for (UINT off = 0; off < got; off += K_ROW_BYTES) {
            UINT n = (got - off < K_ROW_BYTES) ? (got - off) : K_ROW_BYTES;
            st7789_image_write(s_chunk + off, n);
        }
        size -= got;
    }
    uint32_t cycles = __picorv32_rdcycle() - t0;
    uart_puts("slideshow: ");
    uart_puts(name);
    uart_puts(": ");
    uart_putdec(cycles / (SYS_CLK_HZ / 1000u));
    uart_puts(" ms\n");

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
