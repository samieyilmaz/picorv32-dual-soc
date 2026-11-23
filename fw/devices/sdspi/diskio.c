/* Glue between fw/devices/vendor/fatfs/ff.c and fw/devices/sdspi/sdspi.h -- one
 * physical drive (pdrv 0, the only card slot this board has), so unlike
 * FatFs's own diskio.c skeleton (which dispatches pdrv across several
 * possible devices) every function here just forwards straight to the one
 * sdspi_* call it matches. Not part of picorv-devices (the compiled
 * device-driver library): a program adds this as an explicit SOURCES
 * entry only if it actually wants FatFs, the same way it explicitly adds
 * fw/devices/vendor/fatfs/ff.c itself -- see ffconf.h's file header for why
 * this lives in fw/devices/sdspi/ rather than with whatever example uses it.
 */

#include "picorv_soc/picorv_soc.h"
#include "hal/clock/clock.h"
#include "ff.h"
#include "diskio.h"
#include "sdspi.h"
#include "hal/uart/uart.h"

/* Once negotiation is done, with the underpowered-card issue already
 * fixed (see sdspi.c's K_INIT_DIV comment) -- this is purely a question
 * of what this specific wiring can carry. Stepped up one increment at a
 * time from a confirmed-working 1 MHz (DIV=24): 2.5 MHz (DIV=9), 5 MHz
 * (DIV=4) and 8.33 MHz (DIV=2) all confirmed working. 12.5 MHz (DIV=1)
 * and 25 MHz (DIV=0, SD-over-SPI's spec ceiling) originally failed
 * disk_read()/f_mount() with DISK_ERR through a level-shifter module on
 * the SD card's lines; with the card wired bare (no level shifter)
 * instead, 25 MHz (DIV=0) is confirmed working -- the level shifter, not
 * this wiring's own ceiling, was the limit. */
#define K_FAST_DIV CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 25000000u)

static int s_ready;

/* f_mount() only ever sees disk_initialize()'s DSTATUS -- a failure always
 * collapses to FR_NOT_READY with no further detail. sdspi_init() knows
 * exactly which step of the negotiation it was on, so print that here
 * instead of losing it, since this is the only place that still has it. */
static const char *sdspi_status_str(sdspi_status_t s)
{
    switch (s) {
    case SDSPI_OK:               return "OK";
    case SDSPI_ERR_NO_CARD:      return "NO_CARD (no response -- check wiring/power, or no card inserted)";
    case SDSPI_ERR_LEGACY_CARD:  return "LEGACY_CARD (CMD8 answered ILLEGAL_COMMAND -- a real SD ver1 card or an MMC, neither supported)";
    case SDSPI_ERR_BAD_VOLTAGE:  return "BAD_VOLTAGE (CMD8 answered but its echo pattern didn't match -- check wiring/signal integrity)";
    case SDSPI_ERR_INIT_TIMEOUT: return "INIT_TIMEOUT (ACMD41 never left idle)";
    case SDSPI_ERR_OCR:          return "OCR (CMD58 failed)";
    case SDSPI_ERR_IO:           return "IO (a read/write command was rejected or timed out)";
    default:                     return "?";
    }
}

DSTATUS disk_status(BYTE pdrv)
{
    if (pdrv != 0)
        return STA_NOINIT;
    return s_ready ? 0 : STA_NOINIT;
}

DSTATUS disk_initialize(BYTE pdrv)
{
    if (pdrv != 0)
        return STA_NOINIT;

    sdspi_status_t s = sdspi_init(K_FAST_DIV);
    uart_puts("diskio: sdspi_init -> ");
    uart_puts(sdspi_status_str(s));
    uart_putc('\n');

    s_ready = (s == SDSPI_OK);
    return s_ready ? 0 : STA_NOINIT;
}

DRESULT disk_read(BYTE pdrv, BYTE *buff, LBA_t sector, UINT count)
{
    if (pdrv != 0)
        return RES_PARERR;

    if (sdspi_read_blocks((uint32_t)sector, buff, (uint32_t)count) != SDSPI_OK)
        return RES_ERROR;
    return RES_OK;
}

#if FF_FS_READONLY == 0
DRESULT disk_write(BYTE pdrv, const BYTE *buff, LBA_t sector, UINT count)
{
    if (pdrv != 0)
        return RES_PARERR;

    for (UINT i = 0; i < count; i++) {
        if (sdspi_write_block((uint32_t)sector + i, buff + i * 512u) != SDSPI_OK)
            return RES_ERROR;
    }
    return RES_OK;
}
#endif

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buff)
{
    if (pdrv != 0)
        return RES_PARERR;

    switch (cmd) {
    case CTRL_SYNC:
        /* sdspi_write_block() already waits out the card's own busy
         * signal before returning, so there is nothing left to flush.
         * What FatFs' "I am done for now" does need is the read stream
         * sdspi_read_blocks() leaves open: close it so the card is not
         * left selected mid-read. */
        (void)sdspi_stream_end();
        return RES_OK;
    case GET_SECTOR_SIZE:
        *(WORD *)buff = 512u;
        return RES_OK;
    default:
        return RES_PARERR;  /* GET_SECTOR_COUNT/GET_BLOCK_SIZE: only needed by f_mkfs(), FF_USE_MKFS=0 here */
    }
}
