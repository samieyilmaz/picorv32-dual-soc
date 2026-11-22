/* Driver for an SD/SDHC/SDXC card in SPI mode on SPI1 (Pmod JB) -- spi.h's
 * second instance. Hardwired singleton, same reasoning as st7789.h: there
 * is exactly one card slot wired to this board (Pmod JB), so no instance
 * handle is threaded through every call.
 *
 * This is a block device only -- it knows the SD SPI-mode command set
 * (CMD0/CMD8/ACMD41/CMD58/CMD16/CMD17/CMD24) well enough to bring a card
 * out of reset and shift 512-byte sectors, and nothing about what those
 * sectors mean. fw/devices/sdspi/diskio.c layers FatFs (fw/devices/vendor/
 * fatfs/) on top of it through exactly these three calls.
 *
 * Unlike spi.h's other user (st7789.c, which relies on the caller to
 * spi_init() the bus first), sdspi_init() owns spi_init(SPI1, ...) itself:
 * the SD SPI protocol *mandates* both the clock mode (CPOL=0/CPHA=0) and a
 * two-speed clock -- <=400 kHz for the negotiation inside sdspi_init(),
 * then whatever faster rate the card and wiring support once it is up --
 * so that is protocol, not application taste, and belongs in the driver
 * rather than in every caller.
 *
 * MMC cards and SD ver1 cards (no CMD8 response) are not supported --
 * SDSC/SDHC/SDXC ver2+ only. CRC is never enabled: SPI-mode cards default
 * to no CRC checking on every command except CMD0/CMD8 (sent before the
 * card has agreed to anything, so those two are always sent with a real
 * CRC), matching how every minimal SD-over-SPI driver does it.
 */

#ifndef SDSPI_H
#define SDSPI_H

#include <stdint.h>

typedef enum {
    SDSPI_OK = 0,
    SDSPI_ERR_NO_CARD,       /* no/unresponsive card: CMD0 never returned idle */
    SDSPI_ERR_LEGACY_CARD,   /* CMD8 came back ILLEGAL_COMMAND -- a real SD ver1 card or an MMC, neither supported */
    SDSPI_ERR_BAD_VOLTAGE,   /* CMD8 answered but its voltage-pattern echo didn't match what was sent */
    SDSPI_ERR_INIT_TIMEOUT,  /* ACMD41 never left idle state */
    SDSPI_ERR_OCR,           /* CMD58 (read OCR) failed */
    SDSPI_ERR_IO,            /* a read/write command was rejected or timed out */
} sdspi_status_t;

/* Resets the card into SPI mode and negotiates voltage/capacity (SDSC vs
 * SDHC/SDXC block addressing) at <=400 kHz, then switches the bus to
 * fast_div (spi.h's SPI->DIV encoding -- see clock.h's
 * CLOCK_HALFPERIOD_DIV to derive it from a desired SCK) for every call
 * after this one returns SDSPI_OK. */
sdspi_status_t sdspi_init(uint32_t fast_div);

/* Reads/writes exactly one 512-byte sector. lba is a sector number (0 is
 * the very first sector of the card, e.g. the MBR of a partitioned card),
 * regardless of whether the card underneath is byte- or block-addressed --
 * sdspi_init() already resolved that difference. buf must point at (at
 * least) 512 bytes. */
sdspi_status_t sdspi_read_block(uint32_t lba, uint8_t *buf);
sdspi_status_t sdspi_write_block(uint32_t lba, const uint8_t *buf);

/* Reads count consecutive sectors starting at lba into buf (at least
 * count*512 bytes) with one CMD18/CMD12 streaming transfer instead of
 * count separate sdspi_read_block() calls -- see sdspi.c for why that
 * saves anything. count == 0 is a no-op; count == 1 is exactly
 * sdspi_read_block(). */
sdspi_status_t sdspi_read_blocks(uint32_t lba, uint8_t *buf, uint32_t count);

/* Closes the sequential-read stream that sdspi_read_blocks() leaves open
 * between calls (CMD12, busy wait, CS release); a no-op when none is
 * open. Reads that continue exactly where the last one ended reuse the
 * open CMD18 transfer instead of restarting the card, so the card is left
 * SELECTED with a read in progress and the SPI clock stopped. Every other
 * call in this file closes the stream itself before talking to the card,
 * but a caller that stops reading for a while (end of a file, a pause, a
 * long wait before the next read) MUST call this first, or the card stays
 * selected with a read open for the whole pause. Returns SDSPI_ERR_IO if
 * the card did not answer CMD12; the stream is closed from the driver's
 * point of view either way. */
sdspi_status_t sdspi_stream_end(void);

/* Where a block goes decides who moves it. A buffer in shared memory (the
 * mailbox RAM: __SHARED_BSS, or any array placed there) is filled by the DMA
 * engine, the CPU free while it runs; a buffer anywhere else (a core's private
 * RAM, an unaligned pointer) is filled by the CPU, as before. FatFs passes the
 * caller's buffer straight through for a sector-aligned read, so a program that
 * reads a file into a shared buffer gets the DMA path with no change.
 *
 * Total CPU cycles spent waiting for DMA transfers to finish since reset, on
 * this core. The core sleeps (waitirq) for it, woken by the channel's finish
 * interrupt: time it is not executing instructions. Zero until a read has used the
 * DMA path. */
uint32_t sdspi_dma_wait_cycles(void);

/* A buffer address that means "the display": a block read into it goes from the
 * card straight to the display's SPI FIFO by DMA, nothing in RAM in between. It is
 * not an address anything is stored at -- the driver only looks at the pointer, and
 * FatFs only adds sector sizes to it -- so a program passes it as the destination
 * of a whole-sector f_read():
 *
 *   st7789_image_begin();
 *   st7789_stream_begin();                       // panel selected for data
 *   f_read(&file, SDSPI_DISPLAY_SINK, size, &got);
 *   st7789_stream_end();                         // last words out, CS released
 *
 * The read-and-draw of a frame then overlaps instead of running one after the
 * other. The card's per-block token and CRC bytes are not pixel data and never
 * reach the display (the CPU handles them, only the 512 data bytes are moved).
 * Only for a read FatFs hands to disk_read() as whole sectors -- start the file at
 * offset 0 and ask for a multiple of 512 bytes, or the unaligned head and tail
 * FatFs copies out of its own window would be written through this pointer.
 * Reads into any other address are unaffected. */
#define SDSPI_DISPLAY_SINK         ((uint8_t *)0x7F000000u)
#define SDSPI_DISPLAY_SINK_SPAN    0x01000000u
#define SDSPI_IS_DISPLAY_SINK(p)   ((uintptr_t)(p) >= 0x7F000000u && \
                                    (uintptr_t)(p) <  0x7F000000u + SDSPI_DISPLAY_SINK_SPAN)

#endif /* SDSPI_H */
