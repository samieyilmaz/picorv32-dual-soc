/* Driver for the 4-digit 7-segment scanner block in rtl/seg7/seg7.v.
 *
 * The hardware owns the multiplexing: one store to DATA is the entire
 * display update -- no refresh loop, no timer tick, no racing the scan.
 * DATA holds the raw pattern of every digit (see seg7.h); the font lives in
 * fw/devices/seg7/, because what a digit looks like is firmware's business,
 * not the block's. Reset leaves DATA at 0, which is every digit dark.
 */

#include "hal/seg7/seg7.h"

void seg7_write(uint32_t raw)
{
    SEG7->DATA = raw;
}

uint32_t seg7_read(void)
{
    return SEG7->DATA;
}
