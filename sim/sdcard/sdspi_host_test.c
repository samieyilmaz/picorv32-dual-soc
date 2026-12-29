/* Host-side test of fw/devices/sdspi/sdspi.c -- the REAL driver source,
 * compiled unmodified with the host gcc against the mock headers in
 * sim/sdcard/host/ (picorv_soc.h, spi.h, delay.h, clock.h, uart.h), whose SPI1
 * talks to the software SD card below. There is no SD model in the RTL
 * simulation, and the sequential-read stream (a CMD18 transfer left open
 * between sdspi_read_blocks() calls) is exactly the kind of protocol
 * state that is cheap to get subtly wrong, so it is checked here against a
 * card that enforces the host-side rules that matter.
 *
 * The card is an SDHC card (block addressing) in SPI mode, a C state
 * machine fed one byte at a time by sdcard_xfer(). Because it advances
 * ONLY inside sdcard_xfer(), it models a stopped clock for free: between
 * driver calls nothing is clocked, so nothing is sent. What it enforces:
 *   - while a block read is open (CMD18 running, or a CMD17 block in
 *     flight) the only command the host may send is CMD12;
 *   - CMD12 is only legal while a read is open;
 *   - a command must not start while the previous one's busy (0x00) bytes
 *     are still being sent;
 *   - the CMD12 sequence is the real one: a stuff byte, then R1, then
 *     busy until the card reads back 0xFF.
 * It counts CMD17/CMD18/CMD12/CMD24, logs every command and address, and
 * can inject a data-token timeout (the card goes silent mid-stream). The
 * image is deterministic: byte i of sector n is img(n, i). */

#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include "picorv_soc/picorv_soc.h"
#include "hal/spi/spi.h"
#include "sdspi.h"

SPI_TypeDef host_spi1;
uint32_t    host_cycles;

/* the mock DMA engine's world (sim/sdcard/host/hal/dma/dma.h): the "mailbox RAM" and its knobs */
uint8_t     host_mbox[MBOX_SIZE];
int         host_dma_fail_next;
int         host_dma_starts;
uint32_t    host_dma_status;
uint8_t     host_lcd[1 << 16];
uint32_t    host_lcd_n;

#define NSECT 0x100000u

static uint8_t img(uint32_t n, uint32_t i)
{
    return (uint8_t)(n * 37u + i * 11u + (n >> 8) * 5u + (i >> 8) + 1u);
}

/* ---- the software card ------------------------------------------------ */

static struct {
    int      cs;
    int      inited, app, acmd41_polls;

    int      fidx;                    /* >0: inside a 6-byte command frame */
    uint8_t  fr[6];

    uint8_t  respq[16];               /* bytes queued to be shifted out next */
    int      rq_head, rq_tail;

    int      rd_active, rd_multi;     /* a block read is open */
    uint32_t rd_lba;
    int      rd_gap, rd_pos, rd_checked;
    int      stalled;                 /* injected: no token will ever come */
    int      stall_in;                /* -1 off; else block starts to let by first */

    int      wr_pending, wr_active, wr_pos;
    uint32_t wr_lba;
    uint8_t  wr_data[512];

    int      n12, n17, n18, n24;
    uint32_t addr17[256], addr18[256];
    int      cmdlog[1024], ncmd;
    int      violations;
} C;

static void rq_push(uint8_t b) { C.respq[C.rq_tail++ % 16] = b; }
static int  rq_len(void)       { return C.rq_tail - C.rq_head; }

static void violate(const char *what, int cmd)
{
    printf("  card rule violated: %s (cmd %d)\n", what, cmd);
    C.violations++;
}

static void card_reset(void)
{
    memset(&C, 0, sizeof C);
    C.stall_in = -1;
}

static void card_exec(void)
{
    int      cmd = C.fr[0] & 0x3F;
    uint32_t arg = ((uint32_t)C.fr[1] << 24) | ((uint32_t)C.fr[2] << 16) |
                   ((uint32_t)C.fr[3] << 8) | C.fr[4];
    int was_app = C.app;

    C.app = 0;
    if (C.ncmd < 1024)
        C.cmdlog[C.ncmd++] = was_app ? 100 + cmd : cmd;

    rq_push(0xFF);  /* one byte of response latency (NCR) */
    switch (cmd) {
    case 0:  C.inited = 0; C.acmd41_polls = 0; rq_push(0x01); break;
    case 8:  rq_push(0x01); rq_push(0); rq_push(0); rq_push(0x01); rq_push(0xAA); break;
    case 55: C.app = 1; rq_push(C.inited ? 0x00 : 0x01); break;
    case 41:
        if (!was_app) { rq_push(0x05); break; }
        if (++C.acmd41_polls >= 3) { C.inited = 1; rq_push(0x00); }
        else rq_push(0x01);
        break;
    case 58: rq_push(C.inited ? 0x00 : 0x05); rq_push(0xC0); rq_push(0xFF); rq_push(0x80); rq_push(0x00); break;
    case 16: rq_push(0x00); break;
    case 12:
        C.n12++;
        if (!C.rd_active) violate("CMD12 with no read open", cmd);
        C.rd_active = 0; C.stalled = 0;
        /* stuff byte (the 0xFF queued above), R1, then busy */
        rq_push(0x00); rq_push(0x00); rq_push(0x00); rq_push(0x00);
        break;
    case 17: case 18:
        if (!C.inited || arg >= NSECT) { rq_push(0x05); break; }
        if (cmd == 17) { C.n17++; if (C.n17 <= 256) C.addr17[C.n17 - 1] = arg; }
        else           { C.n18++; if (C.n18 <= 256) C.addr18[C.n18 - 1] = arg; }
        C.rd_active = 1; C.rd_multi = (cmd == 18); C.rd_lba = arg;
        C.rd_gap = 1; C.rd_pos = 0; C.rd_checked = 0;
        rq_push(0x00);
        break;
    case 24:
        if (!C.inited || arg >= NSECT) { rq_push(0x05); break; }
        C.n24++; C.wr_lba = arg; C.wr_pending = 1; C.wr_pos = 0;
        rq_push(0x00);
        break;
    default: rq_push(0x05); break;
    }
}

static uint8_t read_gen(void)
{
    if (C.rd_gap > 0) { C.rd_gap--; return 0xFF; }
    if (C.rd_pos == 0 && !C.rd_checked) {
        C.rd_checked = 1;
        if (C.stall_in == 0) { C.stalled = 1; C.stall_in = -1; }
        else if (C.stall_in > 0) C.stall_in--;
    }
    if (C.stalled) return 0xFF;
    uint8_t out;
    if (C.rd_pos == 0)        out = 0xFE;
    else if (C.rd_pos <= 512) out = img(C.rd_lba, (uint32_t)C.rd_pos - 1u);
    else                      out = (C.rd_pos == 513) ? 0xAA : 0x55;
    if (++C.rd_pos == 515) {
        C.rd_pos = 0; C.rd_checked = 0; C.rd_gap = 1; C.rd_lba++;
        if (!C.rd_multi) C.rd_active = 0;
    }
    return out;
}

uint8_t sdcard_xfer(uint8_t tx)
{
    if (!C.cs)
        return 0xFF;  /* deselected: the card ignores the bus and does not advance */

    if (C.wr_active) {
        if (C.wr_pos == 0) {
            if (tx != 0xFE) violate("write data token", 24);
        } else if (C.wr_pos <= 512) {
            C.wr_data[C.wr_pos - 1] = tx;
        }
        if (++C.wr_pos == 515) {
            C.wr_active = 0;
            rq_push(0x05); rq_push(0x00); rq_push(0x00);
        }
        return 0xFF;
    }

    if (C.fidx > 0) {
        C.fr[C.fidx++] = tx;
        if (C.fidx == 6) { C.fidx = 0; card_exec(); }
        return 0xFF;
    }

    if ((tx & 0xC0) == 0x40) {
        int cmd = tx & 0x3F;
        if (C.rd_active && cmd != 12)
            violate("command while a read is open (only CMD12 allowed)", cmd);
        for (int i = C.rq_head; i < C.rq_tail; i++)
            if (C.respq[i % 16] == 0x00) { violate("command during busy", cmd); break; }
        C.rq_head = C.rq_tail = 0;
        C.fr[0] = tx; C.fidx = 1;
        return 0xFF;
    }

    if (rq_len() > 0) {
        uint8_t b = C.respq[C.rq_head++ % 16];
        if (rq_len() == 0 && C.wr_pending) { C.wr_pending = 0; C.wr_active = 1; C.wr_pos = 0; }
        return b;
    }
    if (C.rd_active)
        return read_gen();
    return 0xFF;
}

void sdcard_cs(int asserted)     { C.cs = asserted; }
void sdcard_set_div(uint32_t d)  { (void)d; }

/* ---- the tests -------------------------------------------------------- */

static int fails, checks;

#define CHECK(cond) do { checks++; if (!(cond)) { fails++; \
    printf("  FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } } while (0)

static int data_ok(const uint8_t *buf, uint32_t lba, uint32_t count)
{
    for (uint32_t s = 0; s < count; s++)
        for (uint32_t i = 0; i < 512; i++)
            if (buf[s * 512 + i] != img(lba + s, i))
                return 0;
    return 1;
}

static uint8_t buf[4096];

static void fresh(void)
{
    card_reset();
    host_cycles = 0;
    if (sdspi_init(2u) != SDSPI_OK) { printf("  init failed\n"); fails++; }
}

static int last_cmds_are(int n, const int *want)
{
    if (C.ncmd < n) return 0;
    return memcmp(&C.cmdlog[C.ncmd - n], want, (size_t)n * sizeof(int)) == 0;
}

static void test_a_init(void)
{
    printf("(a) init\n");
    card_reset();
    CHECK(sdspi_init(2u) == SDSPI_OK);
    CHECK(C.inited);
    CHECK(C.cmdlog[0] == 0 && C.cmdlog[1] == 8);   /* CMD0, CMD8 first */
    CHECK(sdspi_read_block(77, buf) == SDSPI_OK);  /* SDHC: lba is the address */
    CHECK(data_ok(buf, 77, 1));
    CHECK(C.addr17[0] == 77);
    CHECK(C.violations == 0);
}

static void test_b_sequential(void)
{
    printf("(b) 113 sequential 2-block reads\n");
    const uint32_t L = 1000;
    fresh();
    for (uint32_t k = 0; k < 113; k++) {
        memset(buf, 0, 1024);
        CHECK(sdspi_read_blocks(L + 2 * k, buf, 2) == SDSPI_OK);
        CHECK(data_ok(buf, L + 2 * k, 2));
    }
    CHECK(C.n18 == 1);
    CHECK(C.n12 == 0);
    CHECK(C.n17 == 0);
    CHECK(C.addr18[0] == L);
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.n12 == 1);
    CHECK(sdspi_stream_end() == SDSPI_OK);   /* nothing open: no second CMD12 */
    CHECK(C.n12 == 1);
    CHECK(C.violations == 0);
}

static void test_c_nonsequential(void)
{
    printf("(c) non-sequential request\n");
    fresh();
    CHECK(sdspi_read_blocks(500, buf, 2) == SDSPI_OK);
    CHECK(sdspi_read_blocks(502, buf, 2) == SDSPI_OK);
    CHECK(C.n18 == 1 && C.n12 == 0);
    CHECK(sdspi_read_blocks(9000, buf, 2) == SDSPI_OK);
    CHECK(C.n12 == 1 && C.n18 == 2 && C.addr18[1] == 9000);
    CHECK(data_ok(buf, 9000, 2));
    CHECK(sdspi_read_blocks(9002, buf, 2) == SDSPI_OK);   /* continues the new run */
    CHECK(data_ok(buf, 9002, 2));
    CHECK(C.n18 == 2 && C.n12 == 1);
    CHECK(sdspi_read_blocks(0, buf, 0) == SDSPI_OK);      /* count 0: no effect */
    CHECK(C.n18 == 2 && C.n12 == 1);
    CHECK(sdspi_read_blocks(9004, buf, 2) == SDSPI_OK);
    CHECK(C.n18 == 2 && C.n12 == 1);
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.n12 == 2);
    CHECK(C.violations == 0);
}

static void test_d_interleaved_single(void)
{
    printf("(d) interleaved single-block read\n");
    const uint32_t L = 2000;
    fresh();
    CHECK(sdspi_read_blocks(L, buf, 2) == SDSPI_OK);
    /* a single block that IS the next one is read from the stream */
    CHECK(sdspi_read_block(L + 2, buf) == SDSPI_OK);
    CHECK(data_ok(buf, L + 2, 1));
    CHECK(C.n17 == 0 && C.n12 == 0 && C.n18 == 1);
    CHECK(sdspi_read_blocks(L + 3, buf, 2) == SDSPI_OK);
    CHECK(data_ok(buf, L + 3, 2));
    CHECK(C.n18 == 1 && C.n12 == 0);
    /* a FAT lookup elsewhere breaks the stream once */
    CHECK(sdspi_read_block(50, buf) == SDSPI_OK);
    CHECK(data_ok(buf, 50, 1));
    CHECK(C.n12 == 1 && C.n17 == 1 && C.addr17[0] == 50);
    /* the old next LBA no longer continues anything: it reopens */
    CHECK(sdspi_read_blocks(L + 5, buf, 2) == SDSPI_OK);
    CHECK(data_ok(buf, L + 5, 2));
    CHECK(C.n18 == 2 && C.addr18[1] == L + 5 && C.n12 == 1);
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.n12 == 2);
    CHECK(C.violations == 0);
}

static void test_e_write_and_reinit(void)
{
    printf("(e) write and re-init close an open stream\n");
    fresh();
    CHECK(sdspi_read_blocks(300, buf, 2) == SDSPI_OK);
    CHECK(C.n12 == 0);
    uint8_t w[512];
    for (int i = 0; i < 512; i++) w[i] = (uint8_t)(i * 3 + 1);
    CHECK(sdspi_write_block(4000, w) == SDSPI_OK);
    CHECK(C.n12 == 1 && C.n24 == 1);
    { const int want[] = { 18, 12, 24 }; CHECK(last_cmds_are(3, want)); }
    CHECK(C.wr_lba == 4000 && memcmp(C.wr_data, w, 512) == 0);
    /* the stream is gone: the old next LBA starts a new CMD18 */
    CHECK(sdspi_read_blocks(302, buf, 2) == SDSPI_OK);
    CHECK(C.n18 == 2 && C.n12 == 1);
    CHECK(data_ok(buf, 302, 2));

    int ncmd = C.ncmd;
    CHECK(sdspi_init(2u) == SDSPI_OK);
    CHECK(C.n12 == 2);
    CHECK(C.cmdlog[ncmd] == 12 && C.cmdlog[ncmd + 1] == 0);  /* CMD12 before CMD0 */
    CHECK(sdspi_read_blocks(304, buf, 2) == SDSPI_OK);       /* not a continuation */
    CHECK(C.n18 == 3);
    CHECK(data_ok(buf, 304, 2));
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.violations == 0);
}

static void test_f_token_timeout(void)
{
    printf("(f) token timeout\n");
    fresh();
    /* during a continuation */
    CHECK(sdspi_read_blocks(100, buf, 2) == SDSPI_OK);
    C.stall_in = 0;                         /* the next block start never comes */
    CHECK(sdspi_read_blocks(102, buf, 2) == SDSPI_ERR_IO);
    CHECK(C.n18 == 1 && C.n12 == 1);
    CHECK(!C.rd_active);
    CHECK(sdspi_stream_end() == SDSPI_OK);  /* already closed: nothing more */
    CHECK(C.n12 == 1);
    CHECK(sdspi_read_blocks(102, buf, 2) == SDSPI_OK);   /* reopens cleanly */
    CHECK(data_ok(buf, 102, 2));
    CHECK(C.n18 == 2);
    CHECK(sdspi_read_blocks(104, buf, 2) == SDSPI_OK);
    CHECK(data_ok(buf, 104, 2));
    CHECK(C.n18 == 2);
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.n12 == 2);

    /* during a fresh read (second block of a new CMD18 never arrives) */
    C.stall_in = 1;
    CHECK(sdspi_read_blocks(700, buf, 2) == SDSPI_ERR_IO);
    CHECK(C.n18 == 3 && C.n12 == 3 && !C.rd_active);
    CHECK(sdspi_read_blocks(702, buf, 2) == SDSPI_OK);   /* NOT treated as a continuation */
    CHECK(C.n18 == 4);
    CHECK(data_ok(buf, 702, 2));
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.violations == 0);
}

static void test_g_noncontiguous(void)
{
    printf("(g) non-contiguous calls: CMD18 + CMD12 per call\n");
    const uint32_t lbas[] = { 100, 110, 90, 90, 500, 20 };   /* forward, back, repeat */
    const int n = (int)(sizeof lbas / sizeof lbas[0]);
    fresh();
    for (int i = 0; i < n; i++) {
        CHECK(sdspi_read_blocks(lbas[i], buf, 2) == SDSPI_OK);
        CHECK(data_ok(buf, lbas[i], 2));
        CHECK(C.n18 == i + 1 && C.n12 == i);   /* each call closes the previous */
    }
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.n18 == n && C.n12 == n);
    for (int i = 0; i < n; i++)
        CHECK(C.addr18[i] == lbas[i]);
    CHECK(C.violations == 0);
}

/* Blocks whose destination is in shared memory (the mailbox RAM, which the DMA
 * engine reaches) are moved by a DMA channel, anything else by the CPU, and the
 * two must be indistinguishable to the card and to the data. A failed transfer
 * must come back as an I/O error with the stream closed, and the next read must
 * start clean. */
static void test_h_dma(void)
{
    printf("(h) blocks in shared memory go by DMA\n");
    const uint32_t L = 3000;
    uint8_t *m = host_mbox;
    fresh();
    host_dma_starts = 0;

    for (uint32_t k = 0; k < 8; k++) {
        memset(m, 0, 1024);
        CHECK(sdspi_read_blocks(L + 2 * k, m, 2) == SDSPI_OK);
        CHECK(data_ok(m, L + 2 * k, 2));
    }
    CHECK(host_dma_starts == 16);                    /* one transfer per block */
    CHECK(C.n18 == 1 && C.n12 == 0);                 /* one stream, as with the CPU path */

    /* the same stream continued into a private buffer: the CPU moves it */
    int before = host_dma_starts;
    memset(buf, 0, 1024);
    CHECK(sdspi_read_blocks(L + 16, buf, 2) == SDSPI_OK);
    CHECK(data_ok(buf, L + 16, 2));
    CHECK(host_dma_starts == before);
    CHECK(C.n18 == 1);

    /* a pointer in shared memory that is not word aligned: not DMA either */
    CHECK(sdspi_read_block(L + 18, m + 1) == SDSPI_OK);
    CHECK(data_ok(m + 1, L + 18, 1));
    CHECK(host_dma_starts == before);

    /* and a word-aligned one, as a single block, is */
    CHECK(sdspi_read_block(L + 19, m + 512) == SDSPI_OK);
    CHECK(data_ok(m + 512, L + 19, 1));
    CHECK(host_dma_starts == before + 1);
    CHECK(sdspi_dma_wait_cycles() > 0);              /* the wait was counted */

    /* a transfer that fails: I/O error, the stream closed, the next read clean */
    CHECK(sdspi_read_blocks(L + 20, m, 2) == SDSPI_OK);   /* reopens a stream */
    int n12_before = C.n12;
    host_dma_fail_next = 1;
    CHECK(sdspi_read_blocks(L + 22, m, 2) == SDSPI_ERR_IO);
    CHECK(C.n12 == n12_before + 1);                  /* the stream was closed */
    CHECK(sdspi_read_blocks(L + 22, m, 2) == SDSPI_OK);
    CHECK(data_ok(m, L + 22, 2));
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.violations == 0);
}

/* A block read into SDSPI_DISPLAY_SINK goes card -> display, no RAM: the 512 data
 * bytes of each block, in order, and only them (not the token or the CRC); reads
 * into any other address in between are not diverted; a failed transfer is an I/O
 * error with the stream closed. */
static void test_i_display_sink(void)
{
    printf("(i) reads into the display sink go card -> display\n");
    const uint32_t L = 4000;
    fresh();
    host_lcd_n = 0;

    CHECK(sdspi_read_blocks(L, SDSPI_DISPLAY_SINK, 3) == SDSPI_OK);
    CHECK(host_lcd_n == 3 * 512);
    CHECK(data_ok(host_lcd, L, 3));                  /* token and CRC bytes would shift this */
    CHECK(C.n18 == 1);

    /* the same stream continued, one block at a time through the sink */
    CHECK(sdspi_read_block(L + 3, SDSPI_DISPLAY_SINK + 1024) == SDSPI_OK);
    CHECK(host_lcd_n == 4 * 512);
    CHECK(data_ok(host_lcd + 3 * 512, L + 3, 1));
    CHECK(C.n18 == 1);

    /* a read into RAM in the middle (FatFs reading its FAT) is not diverted */
    uint32_t before = host_lcd_n;
    CHECK(sdspi_read_block(9000, buf) == SDSPI_OK);
    CHECK(data_ok(buf, 9000, 1));
    CHECK(host_lcd_n == before);

    /* and the sink works after it, from a new position */
    CHECK(sdspi_read_blocks(L + 100, SDSPI_DISPLAY_SINK, 2) == SDSPI_OK);
    CHECK(host_lcd_n == before + 2 * 512);
    CHECK(data_ok(host_lcd + before, L + 100, 2));

    /* a transfer that fails */
    int n12_before = C.n12;
    host_dma_fail_next = 1;
    CHECK(sdspi_read_blocks(L + 102, SDSPI_DISPLAY_SINK, 2) == SDSPI_ERR_IO);
    CHECK(C.n12 == n12_before + 1);
    CHECK(sdspi_stream_end() == SDSPI_OK);
    CHECK(C.violations == 0);
}

int main(void)
{
    test_a_init();
    test_b_sequential();
    test_c_nonsequential();
    test_d_interleaved_single();
    test_e_write_and_reinit();
    test_f_token_timeout();
    test_g_noncontiguous();
    test_h_dma();
    test_i_display_sink();

    printf("%d checks, %d failed\n", checks, fails);
    printf(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return fails ? 1 : 0;
}
