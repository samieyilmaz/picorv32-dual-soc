/* Driver for the 4-digit 7-segment display block in rtl/seg7.v. Split the
 * same way uart.[ch] is: the one-register touches are static inline here,
 * the one loop-heavy converter (decimal -> BCD) lives in seg7.c.
 *
 * The hardware owns the multiplexing: one store to DATA is the entire
 * display update -- no refresh loop, no timer tick, no racing the scan.
 * DATA layout (see picorv_soc.h): [15:0] four hex digits, digit 0 =
 * rightmost; [19:16] decimal points, SEG7_DP(n) per digit.
 */

#ifndef SEG7_H
#define SEG7_H

#include <stdint.h>
#include "picorv_soc.h"

/* Show a 16-bit value as four hex digits (A-F where a nibble exceeds 9).
 * Leaves the DP field alone, so a DP set once survives digit updates. */
static inline void seg7_hex(uint32_t value)
{
    SEG7->DATA = (SEG7->DATA & 0x000F0000u) | (value & 0xFFFFu);
}

/* Set the decimal-point field outright: `digits` is a mask of bits 0..3
 * (bit n = DP of digit n, 1 = lit) -- e.g. seg7_dp(SEG7_DP(1)). */
static inline void seg7_dp(uint32_t digits)
{
    SEG7->DATA = (SEG7->DATA & 0x0000FFFFu) | ((digits & 0xFu) << 16);
}

/* Show v as a decimal number, 0..9999, with dp as the DP mask (same
 * encoding as seg7_dp). v above 9999 saturates: the display cannot show
 * five digits, and wrapping would silently lie. Implemented in seg7.c via
 * hardware DIV/REM (this build is rv32im). */
void seg7_dec(uint32_t v, uint32_t dp);

#endif /* SEG7_H */
