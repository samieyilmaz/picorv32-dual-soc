/* audio_dac: streams a raw 12-bit/11.025 kHz mono PCM file off a FAT32 SD
 * card (FatFs over SPI1, Pmod JB bottom row -- fw/devices/sdspi/sdspi.h) to
 * an MCP4725 DAC (Pmod JB top row, JB7 SCL / JB8 SDA -- fw/devices/
 * mcp4725.h) at I2C fast mode (400 kHz). A couple of minutes of audio at
 * this format is well past either BRAM region (32 KB / 32 KB), so the file is read
 * and played K_CHUNK bytes at a time, never buffered whole.
 *
 * Sample format: little-endian uint16_t, one per sample, value 0..4095
 * (the DAC's full 12-bit range) -- turn an ordinary audio file into this
 * with e.g. `ffmpeg -i in.mp3 -ar 11025 -ac 1 -f s16le -acodec pcm_s16le
 * out.raw`, then fold each signed 16-bit sample down with
 * `(sample + 32768) >> 4`. Put the result on a FAT32 SD card's root
 * directory as AUDIO.BIN (FatFs here is FF_USE_LFN=0, 8.3 short names
 * only -- see fw/devices/sdspi/ffconf.h).
 *
 * Pacing is a plain busy-wait against the CPU cycle counter
 * (__picorv32_rdcycle(), the same idea fw/sdk/hal/delay/delay.h's delay_ms()
 * uses, just per-sample instead of per-interval) rather than a timer IRQ:
 * mcp4725_write()'s own I2C transfer (3780 cycles at DIV=62/~397 kHz --
 * address byte + 2 data bytes, 9 clocks each times 2 phases, plus
 * START/STOP, all times DIV+1) already eats most of one sample period
 * (4535 cycles at 11025 Hz / 50 MHz), leaving ~755 cycles of margin --
 * a plain loop racing that budget directly is simpler to reason about
 * than an ISR racing it from a different stack.
 */

#include "picorv_soc/picorv_soc.h"
#include "hal/clock/clock.h"
#include "hal/uart/uart.h"
#include "hal/i2c/i2c.h"
#include "mcp4725.h"
#include "ff.h"
#include "sdspi.h"

#define K_CHUNK           512u    /* one FAT sector -- matches sdspi.h's own block size */
#define SAMPLE_RATE_HZ    11025u
#define CYCLES_PER_SAMPLE (SYS_CLK_HZ / SAMPLE_RATE_HZ) /* 4535 @ 50 MHz -- ~11026.5 Hz actual, close enough */

static FATFS   s_fs;
static FIL     s_file;
static uint8_t s_chunk[K_CHUNK];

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
    uart_puts("audio_dac: ");
    uart_puts(what);
    uart_puts(": ");
    uart_puts(fresult_str(r));
    uart_putc('\n');

    if (r != FR_OK) {
        uart_puts("audio_dac: halted\n");
        for (;;) {
            /* park */
        }
    }
}

/* Streams the already-open file to the DAC once, K_CHUNK bytes at a
 * time. next_cycle is resynced to "now" at the start of every chunk
 * rather than carried across the f_read() that fetched it -- f_read()
 * can easily take longer than one sample period, and letting the pacing
 * target fall behind across that gap would otherwise burn it off right
 * after by playing a burst of samples back-to-back with no wait at all. */
static void play_file(void)
{
    FSIZE_t size = f_size(&s_file);

    while (size > 0) {
        UINT want = (size < K_CHUNK) ? (UINT)size : K_CHUNK;
        UINT got;
        if (f_read(&s_file, s_chunk, want, &got) != FR_OK || got == 0)
            break;

        uint32_t next_cycle = __picorv32_rdcycle();
        for (UINT i = 0; i + 1 < got; i += 2) {
            uint16_t sample = (uint16_t)(s_chunk[i] | ((uint16_t)s_chunk[i + 1] << 8));

            while ((int32_t)(__picorv32_rdcycle() - next_cycle) < 0) {
                /* busy wait for this sample's slot */
            }
            next_cycle += CYCLES_PER_SAMPLE;

            mcp4725_write(I2C, MCP4725_ADDR, sample, MCP4725_PD_NORMAL);
        }

        size -= got;
    }
}

int main(void)
{
    uart_init();
    uart_puts("audio_dac: 400 kHz I2C DAC playback, 11025 Hz / 12-bit mono\n");

    /* ~396.8 kHz, fast mode, just under the 400 kHz cap -- see i2c.h's
     * DIV formula. */
    i2c_init(I2C, CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 400000u));

    i2c_start(I2C);
    int acked = i2c_write(I2C, (uint8_t)(MCP4725_ADDR << 1));
    i2c_stop(I2C);
    if (!acked) {
        uart_puts("audio_dac: no DAC ACKed at 0x60 -- check wiring\n");
        for (;;) {
            __asm__ volatile ("");
        }
    }

    /* SD card: SPI1 (Pmod JB bottom row), entirely owned by sdspi_init()
     * inside f_mount() (fw/devices/sdspi/diskio.c) -- independent of the
     * I2C bus above, both living on Pmod JB but on different pins. */
    uart_puts("audio_dac: mounting SD card...\n");
    check("f_mount", f_mount(&s_fs, "", 1));

    uart_puts("audio_dac: starting playback, looping forever\n");
    for (;;) {
        check("f_open", f_open(&s_file, "AUDIO.BIN", FA_READ));
        play_file();
        f_close(&s_file);

        /* End of the file: close the read stream sdspi_read_blocks() keeps
         * open between sequential reads (fw/devices/sdspi/sdspi.h)
         * rather than leave the card selected mid-read while the loop
         * restarts. Between chunks inside play_file() it is left open on
         * purpose: the next chunk continues it, and the clock simply
         * stops while the samples are paced out. */
        sdspi_stream_end();
    }
}
