/* See sdspi.h. Implements the standard SD-over-SPI bring-up sequence
 * (Physical Layer Simplified Spec section 7): >=74 idle clocks, CMD0 to
 * force idle state, CMD8 to confirm ver2+ and check the voltage echo,
 * ACMD41 with HCS until the card leaves idle, then CMD58 to read CCS
 * (block- vs byte-addressing) out of the OCR. */

#include "picorv_soc.h"
#include "clock.h"
#include "spi.h"
#include "delay.h"
#include "dma.h"
#include "sdspi.h"

/* The DMA channel a block read uses when its buffer is in shared memory, and
 * how long it may take. The channel is the driver's for the duration of the
 * read (channels are global to both cores): override at build time if another
 * driver already owns channel 1. A 512-byte block takes ~164 us on the wire at
 * full speed, so the limit is generous -- it exists so that a card that stops
 * answering, or a stopped core, cannot leave the driver spinning for ever. */
#ifndef SDSPI_DMA_CH
#define SDSPI_DMA_CH 1u
#endif
#define K_DMA_TIMEOUT_MS 100u

static uint32_t s_dma_wait_cycles;   /* cycles spent waiting for DMA, see sdspi.h */

#define K_CMD0   0u   /* GO_IDLE_STATE */
#define K_CMD8   8u   /* SEND_IF_COND */
#define K_CMD12  12u  /* STOP_TRANSMISSION */
#define K_CMD16  16u  /* SET_BLOCKLEN */
#define K_CMD17  17u  /* READ_SINGLE_BLOCK */
#define K_CMD18  18u  /* READ_MULTIPLE_BLOCK */
#define K_CMD24  24u  /* WRITE_SINGLE_BLOCK */
#define K_CMD41  41u  /* SD_SEND_OP_COND (sent as ACMD41, i.e. after CMD55) */
#define K_CMD55  55u  /* APP_CMD */
#define K_CMD58  58u  /* READ_OCR */

#define K_R1_IDLE          0x01u
#define K_R1_ILLEGAL_CMD   0x04u
#define K_TOKEN_DATA_START 0xFEu
#define K_OCR_CCS          (1u << 6)  /* OCR byte 0 bit 6 (overall bit 30): 1 = SDHC/SDXC (block-addressed) */

/* 390.625 kHz -- the highest rate still inside the <=400 kHz limit the SD
 * spec places on the whole reset/negotiation sequence below. A 100 kHz
 * (DIV=249) diagnostic was tried here at one point to chase intermittent
 * CMD0/CMD55/CMD41/CMD58 failures that turned out to be an underpowered
 * card (a breakout module's regulator wasn't given enough headroom to
 * reach a full 3.3 V) -- it made no difference, correctly ruling out
 * clock speed as the cause before the real one was found, and this rate
 * was restored once it was. */
#define K_INIT_DIV CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 390625u)

static int s_block_addressed;  /* 1 = SDHC/SDXC: lba is already the block number. 0 = SDSC: lba*512 is a byte address. */

/* Sequential-read stream state -- see stream_close() and
 * sdspi_read_blocks() below. While s_stream_open is 1 the card is still
 * inside a CMD18 transfer, CS is still asserted, and the next block it
 * will send is s_stream_next. Every public entry point that talks to the
 * card but is not itself a continuation of that stream must call
 * stream_close() first, or its command would be sent into a card that is
 * still in the middle of a read. */
static int      s_stream_open;
static uint32_t s_stream_next;

static uint8_t xchg(uint8_t b)
{
    return spi_transfer(SPI1, b);
}

static void idle_clocks(uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        xchg(0xFFu);
}

/* Polls MISO (via dummy writes) until the card reports not-busy (reads
 * back 0xFF) or timeout_ms elapses. A card can hold this line busy for a
 * while after certain commands (observed here: after CMD8 before it will
 * accept CMD55, and again after ACMD41 finally reports ready before it
 * will accept CMD58) -- sending a new command into that window gets
 * silently ignored rather than answered with an error, which looks
 * exactly like a dead bus except that it's 100% reproducible rather than
 * intermittent. Time-based, not a fixed poll count: at the <=400 kHz init
 * clock a byte is ~20 us, so a count generous enough for one busy window
 * can still be far short of another -- this is what was wrong with the
 * first version of this function. */
static void wait_ready(uint32_t timeout_ms)
{
    deadline_t d = deadline_start(timeout_ms);

    do {
        if (xchg(0xFFu) == 0xFFu)
            return;
    } while (!deadline_expired(d));
}

/* Polls MISO until it returns something other than 0xFF (a token has
 * arrived) or timeout_ms elapses, returning the last byte read either
 * way. Time-based for the same reason wait_ready() is: a fixed poll
 * count is only as long as it looks at the clock speed in effect when
 * it was chosen, and silently shrinks if that speed ever changes (this
 * is what sdspi_read_block()'s data-token wait used to do, sized for
 * the operational clock at the time). */
static uint8_t wait_token(uint32_t timeout_ms)
{
    deadline_t d = deadline_start(timeout_ms);
    uint8_t token;

    do {
        token = xchg(0xFFu);
        if (token != 0xFFu)
            return token;
    } while (!deadline_expired(d));
    return token;
}

/* Sends one 6-byte command frame and returns the R1 byte (bit 7 still set
 * after the poll loop below means no response / timeout). crc only
 * matters for CMD0 and CMD8 -- the two commands a card must CRC-check
 * before it has agreed to run without one -- so every other caller below
 * passes 0x01 (stop bit set, value otherwise irrelevant). */
static uint8_t send_cmd(uint8_t cmd, uint32_t arg, uint8_t crc)
{
    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    spi_cs_select(SPI1);
    wait_ready(500u);

    xchg(0x40u | cmd);
    xchg((uint8_t)(arg >> 24));
    xchg((uint8_t)(arg >> 16));
    xchg((uint8_t)(arg >> 8));
    xchg((uint8_t)arg);
    xchg(crc);

    /* The spec bounds NCR (command-to-response latency) at 8 bytes, but
     * real cards don't always read the spec -- widened well past that
     * after a card was seen missing a 10-try window here specifically on
     * its first APP_CMD following a successful CMD8. */
    uint8_t r1 = 0xFFu;
    for (int i = 0; i < 64; i++) {
        r1 = xchg(0xFFu);
        if ((r1 & 0x80u) == 0)
            break;
    }
    return r1;
}

/* An "application command" is just CMD55 immediately followed by the real
 * command -- no different framing. */
static uint8_t send_acmd41(uint32_t arg)
{
    send_cmd(K_CMD55, 0, 0x01u);
    return send_cmd(K_CMD41, arg, 0x01u);
}

static uint32_t block_arg(uint32_t lba)
{
    return s_block_addressed ? lba : (lba * 512u);
}

/* Ends an open CMD18 transfer: CMD12 (STOP_TRANSMISSION), the busy wait
 * that follows its R1b, CS release and a trailing clock byte. A no-op
 * when no stream is open. Returns SDSPI_ERR_IO if the card gave no R1 for
 * CMD12, which the callers inside this file ignore (best effort: there is
 * nothing more to try, and the next command's own checks will report a
 * card that is really gone).
 *
 * This is deliberately the very sequence sdspi_read_blocks() used to run
 * at the end of every call, byte for byte: it is only ever reached with
 * the last block's CRC just read and nothing clocked since, which is
 * exactly the card state the old code ended in, so a card that handled
 * the old sequence handles this one -- what changed is only how long the
 * clock may sit stopped before it runs. It goes through the same
 * send_cmd() R1-poll path as every other command: the spec's stuff byte
 * ahead of CMD12's real R1 reads back as 0xFF, which that poll's bit-7
 * check already treats as "not yet" rather than mistaking it for the
 * response. send_cmd()'s own CS toggle is part of that unchanged
 * sequence. */
static sdspi_status_t stream_close(void)
{
    if (!s_stream_open)
        return SDSPI_OK;
    s_stream_open = 0;

    uint8_t r1 = send_cmd(K_CMD12, 0, 0x01u);
    wait_ready(1000u);

    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    return (r1 & 0x80u) ? SDSPI_ERR_IO : SDSPI_OK;
}

/* Wait for the channel the driver just started (with DMA_CTRL_IRQ_EN): the core
 * sleeps in waitirq until the channel stops or K_DMA_TIMEOUT_MS passes (dma.h,
 * dma_wait_sleep), and on a timeout aborts it -- the abort is a finish too, so its
 * interrupt is acknowledged as well. The cycles this takes are counted in
 * s_dma_wait_cycles: the time the core is halted, free for whatever it is made to
 * do instead. Returns the channel's STATUS. */
static uint32_t dma_finish(void)
{
    uint32_t t0 = __picorv32_rdcycle();
    uint32_t st = dma_wait_sleep(SDSPI_DMA_CH, K_DMA_TIMEOUT_MS);
    if (st & DMA_STATUS_BUSY) {
        dma_abort(SDSPI_DMA_CH);
        st = dma_wait(SDSPI_DMA_CH);
        dma_intr_clear(1u << SDSPI_DMA_CH);
    }
    s_dma_wait_cycles += __picorv32_rdcycle() - t0;
    return st;
}

/* One 512-byte data block into dst, by DMA: the same RXN that starts the clocks,
 * then a channel moving the 128 words from SPI1's RXW into memory, paced by the
 * RX FIFO (it takes a word only when a whole word is queued, and the engine stops
 * clocking when the FIFO is full, so neither side ever waits on the bus). The
 * CPU is free from dma_start() to the wait that sees the channel stop -- the core
 * sleeps there (waitirq, woken by the channel's finish interrupt), counted in
 * s_dma_wait_cycles.
 *
 * Returns 1 when all 128 words arrived. On failure (the channel was refused or
 * aborted, or did not finish in time) the transfer is cut and 0 is returned
 * with the RX engine reset (RXN 0 clears the count and the FIFO), so the caller
 * can report an I/O error without a half-finished receive left to run into the
 * next command. */
static int read_data_dma(uint8_t *dst)
{
    /* The channel is this driver's by convention only: if it is still
     * running someone else's transfer (the same driver on the other core,
     * against a SHARED device), starting would be ignored by the hardware
     * and dma_finish() below would then wait on -- and return -- THAT
     * transfer's status. Report the cut instead of fabricating a result. */
    if (dma_busy(SDSPI_DMA_CH))
        return 0;

    spi_read_start(SPI1, 512u);
    dma_start(SDSPI_DMA_CH, SPI1_RXW_ADDR, dma_addr(dst), 128u,
              DMA_CTRL_DST_INC | DMA_CTRL_TREQ(DMA_TREQ_SPI1_RX) | DMA_CTRL_IRQ_EN);

    uint32_t st = dma_finish();

    if (!dma_succeeded(st)) {
        spi_read_abort(SPI1);
        return 0;
    }
    return 1;
}

/* Shifts one 512-byte data block into dst, then consumes its trailing
 * 2-byte CRC, on the burst path (rtl/spi_master.v's RXN/RXW). Where the
 * block goes decides who moves it:
 *
 *   - dst in shared memory (the mailbox RAM, which the DMA engine reaches):
 *     the engine, see read_data_dma().
 *   - dst inside the SDSPI_DISPLAY_SINK range: nothing in RAM at all, the block
 *     goes from SPI1's RXW straight to the display's TXW, see read_data_display().
 *   - anywhere else (a core's private RAM, which it does not reach, or a
 *     pointer that is not word aligned): the CPU, one spi_read_word() per
 *     4 bytes. One spi_read_start() clocks the whole block in (MOSI held
 *     0xFF, the card's data dummy) while the CPU pops it -- the wire's
 *     16-clock byte floor with the CPU's ~15-clock word loop hidden
 *     underneath it, where the old xchg() loop made every loop
 *     instruction ADD to the shift time. The RXW loads' blocking is the
 *     pacing: when the FIFO is empty the bus stalls until the engine has
 *     produced, and when the CPU falls behind the engine stops clocking
 *     (rtl/spi_master.v, RXN backpressure).
 *
 * The CRC is NOT another spi_read_word(): the block is 514 bytes, so a
 * fourth word would block forever against an engine that stops at 514
 * (pops must stay within the RXN count, see spi.h). The CRC goes through
 * an RXN of its own, then spi_rx_wait() (the bytes are still being
 * clocked when the CPU arrives) and two DATA pops, which on the burst
 * path drain the same RX FIFO one byte at a time.
 *
 * Returns 1 when the block arrived, 0 when the DMA path failed. */
static int read_data_display(void);

static int read_block_data(uint8_t *dst)
{
    if (SDSPI_IS_DISPLAY_SINK(dst)) {
        if (!read_data_display())
            return 0;
    } else if (dma_reachable(dst, 512u)) {
        if (!read_data_dma(dst))
            return 0;
    } else {
        spi_read_start(SPI1, 512u);
        for (int i = 0; i < 512; i += 4) {
            uint32_t w = spi_read_word(SPI1);
            dst[i]     = (uint8_t)w;
            dst[i + 1] = (uint8_t)(w >>  8);
            dst[i + 2] = (uint8_t)(w >> 16);
            dst[i + 3] = (uint8_t)(w >> 24);
        }
    }
    spi_read_start(SPI1, 2u);              /* trailing CRC, unused -- see sdspi.h */
    spi_rx_wait(SPI1, 2u);
    (void)spi_read_byte(SPI1);
    (void)spi_read_byte(SPI1);
    return 1;
}

/* The "buffer" is the display: one block, SPI1's RXW straight into JA's TXW. Both
 * addresses are fixed, so the channel increments neither; it is paced by the SD
 * side only (a word is taken when a whole word is queued). The write into the
 * display's TX FIFO can in principle find it full and wait for room, but that FIFO
 * drains by itself at the same one byte per sixteen clocks the card fills this one
 * at, so the wait is a fraction of a word, never a deadlock. Same failure handling
 * as read_data_dma(). */
static int read_data_display(void)
{
    /* Same channel-ownership guard as read_data_dma(). */
    if (dma_busy(SDSPI_DMA_CH))
        return 0;

    spi_read_start(SPI1, 512u);
    dma_start(SDSPI_DMA_CH, SPI1_RXW_ADDR, SPI_TXW_ADDR, 128u,
              DMA_CTRL_TREQ(DMA_TREQ_SPI1_RX) | DMA_CTRL_IRQ_EN);

    uint32_t st = dma_finish();

    if (!dma_succeeded(st)) {
        spi_read_abort(SPI1);
        return 0;
    }
    return 1;
}

uint32_t sdspi_dma_wait_cycles(void)
{
    return s_dma_wait_cycles;
}

/* Reads count more blocks from the open stream into buf and advances
 * s_stream_next. Requires s_stream_open. On a missing data token the
 * stream is closed (best-effort CMD12, same as a normal end) and
 * SDSPI_ERR_IO is returned with s_stream_open left 0: after an error the
 * card's position is not trustworthy, so the next read starts a fresh
 * CMD18 rather than assuming a continuation. */
static sdspi_status_t stream_read(uint8_t *buf, uint32_t count)
{
    for (uint32_t i = 0; i < count; i++) {
        uint8_t token = wait_token(200u);
        if (token != K_TOKEN_DATA_START) {
            (void)stream_close();
            return SDSPI_ERR_IO;
        }
        if (!read_block_data(buf + i * 512u)) {
            (void)stream_close();
            return SDSPI_ERR_IO;
        }
    }
    s_stream_next += count;
    return SDSPI_OK;
}

sdspi_status_t sdspi_stream_end(void)
{
    return stream_close();
}

sdspi_status_t sdspi_init(uint32_t fast_div)
{
    /* A re-init must not start with a read still open on the card. */
    (void)stream_close();
    s_block_addressed = 0;

    spi_init(SPI1, K_INIT_DIV, SPI_MODE0);
    delay_ms(10);

    /* >=74 clock cycles with CS deasserted so the card can finish its own
     * power-up before it ever sees a command. */
    spi_cs_deselect(SPI1);
    idle_clocks(10);

    if (send_cmd(K_CMD0, 0, 0x95u) != K_R1_IDLE) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_NO_CARD;
    }

    /* CMD8 also probes for SD ver2+: a ver1 card or an MMC answers
     * ILLEGAL_COMMAND here, which this driver doesn't support (see
     * sdspi.h). Distinguished from a bad echo below since they point at
     * very different problems -- one is a real legacy card, the other is
     * a wiring/signal-integrity issue on an otherwise-supported card. */
    uint8_t r1_cmd8 = send_cmd(K_CMD8, 0x1AAu, 0x87u);
    if (r1_cmd8 != K_R1_IDLE) {
        spi_cs_deselect(SPI1);
        /* bit 7 set means no response at all (the 10-try poll in send_cmd()
         * ran out) rather than a real R1 -- treat that as NO_CARD, same as
         * CMD0 getting no response, instead of misreading 0xFF's set bits
         * as ILLEGAL_COMMAND. */
        if (r1_cmd8 & 0x80u) {
            return SDSPI_ERR_NO_CARD;
        }
        return (r1_cmd8 & K_R1_ILLEGAL_CMD) ? SDSPI_ERR_LEGACY_CARD : SDSPI_ERR_NO_CARD;
    }
    uint8_t r7[4];
    for (int i = 0; i < 4; i++)
        r7[i] = xchg(0xFFu);
    if (r7[2] != 0x01u || r7[3] != 0xAAu) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_BAD_VOLTAGE;
    }

    /* ACMD41 with HCS (bit 30) set, telling the card the host understands
     * SDHC/SDXC. Polled until it leaves idle; the iteration cap is far
     * more than the spec's 1 s timeout ever needs at 400 kHz. */
    uint8_t r1;
    uint32_t tries = 0;
    do {
        r1 = send_acmd41(1u << 30);
        if (++tries > 0xFFFFu) {
            spi_cs_deselect(SPI1);
            return SDSPI_ERR_INIT_TIMEOUT;
        }
    } while (r1 != 0x00u);

    /* CMD58: OCR bit 30 (CCS) selects block- vs byte-addressing; only
     * meaningful once ACMD41 reports the card out of idle. */
    if (send_cmd(K_CMD58, 0, 0x01u) != 0x00u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_OCR;
    }
    uint8_t ocr0 = xchg(0xFFu);
    xchg(0xFFu); xchg(0xFFu); xchg(0xFFu);
    s_block_addressed = (ocr0 & K_OCR_CCS) != 0;
    spi_cs_deselect(SPI1);

    /* SDHC/SDXC cards are always 512-byte blocks; an SDSC card must be
     * told explicitly, since some default to a different block length. */
    if (!s_block_addressed) {
        if (send_cmd(K_CMD16, 512u, 0x01u) != 0x00u) {
            spi_cs_deselect(SPI1);
            return SDSPI_ERR_IO;
        }
        spi_cs_deselect(SPI1);
    }

    spi_init(SPI1, fast_div, SPI_MODE0);
    return SDSPI_OK;
}

/* A single block that happens to be the next one of an open stream is
 * read from the stream (no command at all); anything else ends the stream
 * first and does a plain CMD17. FatFs interleaves single-sector FAT and
 * directory reads between data runs: that costs one stream break, and the
 * next data read simply reopens it. */
sdspi_status_t sdspi_read_block(uint32_t lba, uint8_t *buf)
{
    if (s_stream_open && lba == s_stream_next)
        return stream_read(buf, 1u);

    (void)stream_close();

    if (send_cmd(K_CMD17, block_arg(lba), 0x01u) != 0x00u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    uint8_t token = wait_token(200u);
    if (token != K_TOKEN_DATA_START) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    if (!read_block_data(buf)) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    return SDSPI_OK;
}

/* CMD18 (READ_MULTIPLE_BLOCK) streams consecutive sectors under one
 * command instead of paying a per-sector CMD17 (6-byte command + R1
 * poll); each sector still carries its own K_TOKEN_DATA_START/CRC (that
 * is inherent to the block-transfer protocol). count <= 1 falls back to
 * sdspi_read_block(), where CMD18+CMD12 would just be CMD17 with extra
 * steps.
 *
 * The stream is left OPEN when the call returns: no CMD12, CS still
 * asserted, no clock running. The caller (FatFs, via disk_read(), 1 KB
 * at a time for a file read) usually asks for the very next sectors right
 * away, and restarting the card each time -- a fresh CMD18 at an
 * arbitrary address costs the card a start-up latency of its own, plus
 * the command, response and CMD12 busy-wait traffic -- was about 0.3 ms
 * per call, ~34 ms of a 129 ms frame. So a request that starts exactly at
 * s_stream_next just continues: wait for the next data token and shift
 * the blocks out, no command. Anything else closes the stream first
 * (stream_close()) and starts a new CMD18.
 *
 * CS stays low and the clock simply stops between calls: in SPI mode the
 * card shifts out only while it is clocked and has no timeout on the
 * host, so a stopped clock just pauses the transfer where it is. What it
 * must NOT see is another command other than CMD12 while a read is open,
 * hence every other public entry point closes the stream first. The
 * price is that a caller which stops reading for a while must call
 * sdspi_stream_end(), or the card stays selected with a read open (see
 * sdspi.h).
 *
 * Errors: if the CMD18 is rejected nothing is open, CS is released and
 * SDSPI_ERR_IO is returned as before. If a data token never arrives, in a
 * continuation or a fresh read, the stream is closed with a best-effort
 * CMD12 and left closed, and SDSPI_ERR_IO is returned as before: the
 * next call starts from a clean CMD18. */
sdspi_status_t sdspi_read_blocks(uint32_t lba, uint8_t *buf, uint32_t count)
{
    if (count <= 1u)
        return (count == 0u) ? SDSPI_OK : sdspi_read_block(lba, buf);

    if (!(s_stream_open && lba == s_stream_next)) {
        (void)stream_close();

        if (send_cmd(K_CMD18, block_arg(lba), 0x01u) != 0x00u) {
            spi_cs_deselect(SPI1);
            return SDSPI_ERR_IO;
        }
        s_stream_open = 1;
        s_stream_next = lba;
    }

    return stream_read(buf, count);
}

sdspi_status_t sdspi_write_block(uint32_t lba, const uint8_t *buf)
{
    (void)stream_close();

    if (send_cmd(K_CMD24, block_arg(lba), 0x01u) != 0x00u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    xchg(K_TOKEN_DATA_START);
    for (int i = 0; i < 512; i++)
        xchg(buf[i]);
    xchg(0xFFu); xchg(0xFFu);  /* dummy CRC -- unused, see sdspi.h */

    uint8_t resp = xchg(0xFFu);
    if ((resp & 0x1Fu) != 0x05u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    /* MISO idles at 0 while the card is busy programming and returns to
     * 0xFF once done -- the same condition wait_ready() already polls
     * for. No spec bound on how long a write can take, so 1 s is
     * deliberately generous rather than provably sufficient. */
    wait_ready(1000u);

    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    return SDSPI_OK;
}
