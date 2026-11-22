/* Bitbang SPI-mode-0 driver for the onboard QSPI flash -- see flash_spi.h
 * for the invariant this exists to preserve (the memory-mapped flash
 * window is never touched).
 *
 * Every transfer below goes through SPIMEM->CFG with config_en (bit 31)
 * left clear: IO0 is driven as MOSI (OE0 set for the whole command), IO1
 * is read back as MISO from the live pin bits CFG returns in [3:0]. CSB
 * (bit 5) is left clear -- selected -- across an entire multi-byte
 * command by simply never setting it in any CFG write until the command
 * is done; only flash_cs_deassert() ever sets it. Mode 0: CLK idles low,
 * data is placed on DO0 while CLK is low and the flash samples it on the
 * rising edge; we sample its MISO response the same way, right after
 * raising CLK.
 *
 * A CFG write and the CFG read that follows it are two separate,
 * multi-cycle picorv32 bus transactions (a store then a load), so by the
 * time the read actually happens config_clk/config_csb (registered in
 * spimemio, one cycle behind the write) have long since settled -- no
 * extra delay is needed between them.
 */

#include "flash_spi.h"
#include "picorv_soc.h"
#include "delay.h"

/* ---- pin control ----------------------------------------------------- */

static inline void flash_cs_assert(void)
{
    /* OE0 driven, CSB (bit 5) and CLK (bit 4) both low -- selected, idle. */
    SPIMEM->CFG = SPIMEM_CFG_OE0;
}

static inline void flash_cs_deassert(void)
{
    SPIMEM->CFG = SPIMEM_CFG_OE0 | SPIMEM_CFG_CSB;
}

/* One byte, MSB first. CSB is whatever the caller already set up (left
 * alone here) so this can be chained across a whole command. */
static uint8_t flash_xfer_byte(uint8_t out)
{
    uint8_t in = 0;

    for (int i = 7; i >= 0; i--) {
        uint32_t bit = (out >> i) & 1u;

        SPIMEM->CFG = SPIMEM_CFG_OE0 | bit;                       /* CLK low, drive bit */
        SPIMEM->CFG = SPIMEM_CFG_OE0 | bit | SPIMEM_CFG_CLK;      /* CLK high: flash samples/drives */
        in = (uint8_t)((in << 1) | ((SPIMEM->CFG >> 1) & 1u));    /* sample MISO (IO1) */
    }
    SPIMEM->CFG = SPIMEM_CFG_OE0;   /* CLK back low, ready for the next byte */
    return in;
}

static void flash_send_addr(uint32_t addr)
{
    flash_xfer_byte((uint8_t)(addr >> 16));
    flash_xfer_byte((uint8_t)(addr >> 8));
    flash_xfer_byte((uint8_t)addr);
}

/* ---- commands ---------------------------------------------------------- */

void flash_init(void)
{
    flash_cs_assert();
    flash_xfer_byte(0xFF);         /* exit continuous-read, in case a prior
                                     * run left the chip in that mode */
    flash_cs_deassert();

    flash_cs_assert();
    flash_xfer_byte(0xAB);         /* release from power-down */
    flash_cs_deassert();
}

uint32_t flash_jedec(void)
{
    uint8_t b0, b1, b2;

    flash_cs_assert();
    flash_xfer_byte(0x9F);
    b0 = flash_xfer_byte(0x00);
    b1 = flash_xfer_byte(0x00);
    b2 = flash_xfer_byte(0x00);
    flash_cs_deassert();

    return (uint32_t)b0 | ((uint32_t)b1 << 8) | ((uint32_t)b2 << 16);
}

uint8_t flash_status(void)
{
    uint8_t sr;

    flash_cs_assert();
    flash_xfer_byte(0x05);
    sr = flash_xfer_byte(0x00);
    flash_cs_deassert();

    return sr;
}

/* SR[5:2] are the four block-protect bits on the MX25L3233F. Never write
 * the status register (there is no such function in this file at all):
 * doing so could clear the flash's own persistent Quad-Enable bit, which
 * the bitstream's own SPIx4 configuration load depends on. */
int flash_bp_set(void)
{
    return (flash_status() & 0x3Cu) != 0;
}

void flash_read_begin(uint32_t addr)
{
    flash_cs_assert();
    flash_xfer_byte(0x03);
    flash_send_addr(addr);
}

uint8_t flash_read_byte(void)
{
    return flash_xfer_byte(0x00);
}

void flash_read_end(void)
{
    flash_cs_deassert();
}

void flash_read(uint32_t addr, uint8_t *buf, uint32_t len)
{
    flash_read_begin(addr);
    for (uint32_t i = 0; i < len; i++)
        buf[i] = flash_read_byte();
    flash_read_end();
}

static void flash_write_enable(void)
{
    flash_cs_assert();
    flash_xfer_byte(0x06);
    flash_cs_deassert();
}

/* Returns 0, or -1 if WIP never cleared within the budget (see the
 * implementation). */
static int flash_wait_wip(void)
{
    /* Every other wait in this file is deadline-bounded by design; this one
     * must be too, or a part with SR[0] stuck high (or no part at all, MISO
     * floating high) wedges the bootloader mid-command with no NAK and no
     * recovery short of a power cycle. 60 s at 50 MHz covers the chip-erase
     * maximum of this part family with margin (sector and page operations
     * are milliseconds; the host allows five minutes, but it is watching the
     * ACK we would never send, and will time out on its own). */
    deadline_t d = deadline_start_cycles(60u * SYS_CLK_HZ);
    while (flash_status() & 0x01u) {   /* SR[0] = write-in-progress */
        if (deadline_expired(d))
            return -1;
    }
    return 0;
}

int flash_erase_4k(uint32_t addr)
{
    if (flash_bp_set())
        return -1;

    flash_write_enable();
    flash_cs_assert();
    flash_xfer_byte(0x20);
    flash_send_addr(addr);
    flash_cs_deassert();

    return flash_wait_wip();
}

int flash_erase_chip(void)
{
    if (flash_bp_set())
        return -1;

    flash_write_enable();
    flash_cs_assert();
    flash_xfer_byte(0xC7);         /* CE: chip erase, no address operand */
    flash_cs_deassert();

    return flash_wait_wip();
}

int flash_program_page(uint32_t addr, const uint8_t *buf, uint32_t len)
{
    if (len < 1 || len > 256)
        return -1;
    if (flash_bp_set())
        return -1;

    flash_write_enable();
    flash_cs_assert();
    flash_xfer_byte(0x02);
    flash_send_addr(addr);
    for (uint32_t i = 0; i < len; i++)
        flash_xfer_byte(buf[i]);
    flash_cs_deassert();

    return flash_wait_wip();
}

void flash_release(void)
{
    flash_cs_deassert();
    /* config_en=1: spimemio resumes memory-mapped mode and replays its own
     * 0xFF/0xAB/0x03 init sequence. This write sets every cfgreg field, so
     * put the dummy-cycle count back to its reset value (8) too -- the app
     * then sees the register exactly as it would after a plain reset. */
    SPIMEM->CFG = SPIMEM_CFG_EN | (8u << 16);
}
