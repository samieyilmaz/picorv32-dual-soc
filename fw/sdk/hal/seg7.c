/* Decimal -> BCD for the 7-segment display. Pulls one decimal digit at a
 * time with '%'/'/' by 10 (hardware DIV/REM -- this build is rv32im) and
 * packs each into its nibble, least significant digit first, matching
 * DATA's digit-0-is-rightmost layout. This used to be a shift-and-correct
 * double-dabble loop, from when rv32i had no divide; four div/rem pairs
 * replace what was a 14-iteration bit-serial loop.
 */

#include "seg7.h"

void seg7_dec(uint32_t v, uint32_t dp)
{
    uint32_t bcd = 0;

    if (v > 9999u)
        v = 9999u;

    for (uint32_t n = 0; n < 16u; n += 4u) {
        bcd |= (v % 10u) << n;
        v /= 10u;
    }

    SEG7->DATA = ((dp & 0xFu) << 16) | bcd;
}
