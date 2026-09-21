/* See sdspi.h. Implements the standard SD-over-SPI bring-up sequence
 * (Physical Layer Simplified Spec section 7): >=74 idle clocks, CMD0 to
 * force idle state, CMD8 to confirm ver2+ and check the voltage echo,
 * ACMD41 with HCS until the card leaves idle, then CMD58 to read CCS
 * (block- vs byte-addressing) out of the OCR. */

#include "picorv_soc.h"
#include "clock.h"
#include "spi.h"
#include "delay.h"
#include "sdspi.h"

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

sdspi_status_t sdspi_init(uint32_t fast_div)
{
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

sdspi_status_t sdspi_read_block(uint32_t lba, uint8_t *buf)
{
    if (send_cmd(K_CMD17, block_arg(lba), 0x01u) != 0x00u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    uint8_t token = wait_token(200u);
    if (token != K_TOKEN_DATA_START) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    for (int i = 0; i < 512; i++)
        buf[i] = xchg(0xFFu);
    xchg(0xFFu); xchg(0xFFu);  /* trailing CRC, unused -- see sdspi.h */

    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    return SDSPI_OK;
}

/* CMD18 (READ_MULTIPLE_BLOCK) streams count consecutive sectors under one
 * command instead of paying sdspi_read_block()'s per-sector CMD17 framing
 * (6-byte command + R1 poll) count times -- each sector still carries its
 * own K_TOKEN_DATA_START/CRC (that part is inherent to the block-transfer
 * protocol, not avoidable here), but the command overhead amortizes over
 * the whole run instead of repeating every 512 bytes. Falls back to
 * sdspi_read_block() for count<=1, where CMD18+CMD12 would just be CMD17
 * with extra steps. */
sdspi_status_t sdspi_read_blocks(uint32_t lba, uint8_t *buf, uint32_t count)
{
    if (count <= 1u)
        return (count == 0u) ? SDSPI_OK : sdspi_read_block(lba, buf);

    if (send_cmd(K_CMD18, block_arg(lba), 0x01u) != 0x00u) {
        spi_cs_deselect(SPI1);
        return SDSPI_ERR_IO;
    }

    sdspi_status_t status = SDSPI_OK;
    for (uint32_t i = 0; i < count; i++) {
        uint8_t token = wait_token(200u);
        if (token != K_TOKEN_DATA_START) {
            status = SDSPI_ERR_IO;
            break;
        }
        uint8_t *dst = buf + i * 512u;
        for (int j = 0; j < 512; j++)
            dst[j] = xchg(0xFFu);
        xchg(0xFFu); xchg(0xFFu);  /* trailing CRC, unused -- see sdspi.h */
    }

    /* CMD12 (STOP_TRANSMISSION) even after a mid-stream error, so the card
     * leaves streaming mode and the next command isn't silently ignored.
     * Goes through the same send_cmd() R1-poll path as every other
     * command: the spec's stuff byte ahead of CMD12's real R1 reads back
     * as 0xFF, which that poll's bit-7 check already treats as "not yet"
     * rather than mistaking it for the response. */
    send_cmd(K_CMD12, 0, 0x01u);
    wait_ready(1000u);

    spi_cs_deselect(SPI1);
    xchg(0xFFu);
    return status;
}

sdspi_status_t sdspi_write_block(uint32_t lba, const uint8_t *buf)
{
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
