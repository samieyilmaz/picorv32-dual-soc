/* dualcore_sd: the real SD driver (fw/devices/sdspi/sdspi.c) reading from a
 * modelled card (sim/sdcard_model.v) on the real SoC, run by sim/tb_dual.v as
 * mode 5. A test image, not an example to learn from; it sits next to the
 * dualcore tests because it needs the same harness.
 *
 * What it covers that the host test (sim/sdspi_host_test.c) cannot: the
 * driver working together with rtl/spi_master.v's burst path -- RXN to clock a
 * block in, RXW to pop it four bytes at a time -- driven by a CPU that is not
 * an ideal consumer. The CPU runs from flash through the cache, so it stalls
 * for hundreds of clocks on a miss while the engine clocks a byte every 16;
 * with a 32-byte RX FIFO that overflows unless the engine stops when the FIFO
 * is full. It did not, on the board, and a block read hung at a different word
 * on every run. A word-order bug in RXW (first byte in the wrong lane) would
 * have shown up here as every block failing its pattern check.
 *
 * Whether the driver's RXW loop actually stalls depends on where the linker put
 * it: warm in the cache it never does, and a build that happened to pass in
 * simulation hung on the board for exactly that reason. So every step starts
 * with evict_cache(), which reads a flash array twice the cache's size and
 * leaves the driver's code cold -- the loop then takes its misses (a 16-byte
 * line is ~300 clocks on the single-bit flash, a loop body spans several) while
 * the engine is already clocking bytes, as it does on the board whatever the
 * layout. (Verified: with the engine's backpressure removed this image hangs.)
 *
 * The sequence is chosen to walk the driver's stream states, and the
 * testbench checks the card's own command counts, so a stream that failed to
 * continue (extra CMD18s) or to close (missing CMD12s) fails there:
 *
 *   A  read_blocks(100, 16)    opens a CMD18 stream             CMD18 #1
 *   B  read_blocks(116, 8)     continues it, no command
 *   C  read_block(124)         a single block that continues it
 *   D  read_block(5000)        not sequential: closes (CMD12 #1), CMD17 #1
 *   E  read_blocks(7000, 16)   a fresh stream                   CMD18 #2
 *   F  stream_end()            closes it                        CMD12 #2
 *   G  read_blocks(7016, 16)   after a close: a fresh stream    CMD18 #3
 *   H  stream_end()                                             CMD12 #3
 *
 * Core 0 reports on the LEDs: 0x600D when every block matched, 0xE0nn for the
 * check that failed. Core 1 is started only so the harness's start-up checks
 * hold; it idles and is given no peripheral.
 */

#include "picorv_soc.h"
#include "ipc.h"
#include "clock.h"
#include "sdspi.h"

#define K_FAST_DIV CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 25000000u)

static uint8_t g_buf[16 * 512];

/* 16 KB of flash (const data): twice the 8 KB cache, so reading one word per
 * 16-byte line leaves no earlier line resident. Not all zero, and read through
 * a volatile pointer, so the compiler can neither place it in .bss nor fold the
 * reads away. */
static const uint32_t g_evict[4096] = { 0x5EEDu, 1u, 2u, 3u };

static uint32_t evict_cache(void)
{
    const volatile uint32_t *p = g_evict;
    uint32_t sum = 0;
    for (uint32_t i = 0; i < 4096u; i += 4u)      /* one word per 16-byte line */
        sum += p[i];
    return sum;
}

/* sim/sdcard_model.v's img(): block n, byte i */
static uint8_t img(uint32_t n, uint32_t i)
{
    return (uint8_t)(n * 37u + i * 11u + (n >> 8) * 5u + (i >> 8) + 1u);
}

static void core1_main(void)
{
    for (;;)
        ;
}

static void fail(unsigned n)
{
    GPIO->OUT = 0xE000u | n;
    for (;;)
        ;
}

/* count blocks starting at lba must hold the card's pattern */
static int blocks_match(uint32_t lba, uint32_t count)
{
    for (uint32_t b = 0; b < count; b++)
        for (uint32_t i = 0; i < 512u; i++)
            if (g_buf[b * 512u + i] != img(lba + b, i))
                return 0;
    return 1;
}

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    GPIO->OUT = 0x0001u;
    if (ipc_setup(0, 0, core1_main) != IPC_OK)
        fail(1);

    GPIO->OUT = 0x0002u;
    if (sdspi_init(K_FAST_DIV) != SDSPI_OK)
        fail(2);

    GPIO->OUT = 0x0003u;
    (void)evict_cache();
    if (sdspi_read_blocks(100u, g_buf, 16u) != SDSPI_OK)                  fail(0x10);
    if (!blocks_match(100u, 16u))                                          fail(0x11);

    (void)evict_cache();
    if (sdspi_read_blocks(116u, g_buf, 8u) != SDSPI_OK)                   fail(0x20);
    if (!blocks_match(116u, 8u))                                           fail(0x21);

    (void)evict_cache();
    if (sdspi_read_block(124u, g_buf) != SDSPI_OK)                        fail(0x30);
    if (!blocks_match(124u, 1u))                                           fail(0x31);

    (void)evict_cache();
    if (sdspi_read_block(5000u, g_buf) != SDSPI_OK)                       fail(0x40);
    if (!blocks_match(5000u, 1u))                                          fail(0x41);

    (void)evict_cache();
    if (sdspi_read_blocks(7000u, g_buf, 16u) != SDSPI_OK)                 fail(0x50);
    if (!blocks_match(7000u, 16u))                                         fail(0x51);
    if (sdspi_stream_end() != SDSPI_OK)                                   fail(0x52);

    (void)evict_cache();
    if (sdspi_read_blocks(7016u, g_buf, 16u) != SDSPI_OK)                 fail(0x60);
    if (!blocks_match(7016u, 16u))                                         fail(0x61);
    if (sdspi_stream_end() != SDSPI_OK)                                   fail(0x62);

    GPIO->OUT = 0x600Du;
    for (;;)
        __asm__ volatile ("");
}
