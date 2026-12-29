/* The font and number formatting for the Basys 3's 4-digit 7-segment
 * display, on top of the raw scanner in hal/seg7/. The block in rtl/seg7/seg7.v
 * takes one raw byte per digit and scans them; everything about what a
 * digit looks like is decided here, so a new symbol or a different panel
 * needs no hardware change.
 *
 * Pattern byte: bit 0..6 = segments A..G, bit 7 = decimal point, 1 = lit,
 * the layout rtl/seg7/seg7.v documents. Digit 0 is the rightmost byte of the
 * word the hardware takes.
 */

#include "seg7_display.h"
#include "hal/seg7/seg7.h"

/* Segment patterns for 0..F, active high (a set bit lights that segment).
 * Standard table: 0 is ABCDEF, 1 is BC, 8 is everything, and so on; the
 * lowercase b and d are used for B and D so they cannot be mistaken for 8
 * and 0. Lives in flash (rodata) and is read in place. */
static const uint8_t font[16] = {
    0x3F, /* 0  abcdef.  */
    0x06, /* 1  .bc....  */
    0x5B, /* 2  ab.de.g  */
    0x4F, /* 3  abcd..g  */
    0x66, /* 4  .bc..fg  */
    0x6D, /* 5  a.cd.fg  */
    0x7D, /* 6  a.cdefg  */
    0x07, /* 7  abc....  */
    0x7F, /* 8  abcdefg  */
    0x6F, /* 9  abcd.fg  */
    0x77, /* A  abc.efg  */
    0x7C, /* b  ..cdefg  */
    0x39, /* C  a..def.  */
    0x5E, /* d  .bcde.g  */
    0x79, /* E  a..defg  */
    0x71, /* F  a...efg  */
};

/* Pack four pattern bytes into the word the scanner takes: digit 0 in the
 * lowest byte. */
static uint32_t pack(const uint8_t d[4])
{
    return (uint32_t)d[0] | ((uint32_t)d[1] << 8) |
           ((uint32_t)d[2] << 16) | ((uint32_t)d[3] << 24);
}

/* Add the decimal point of digit n to its pattern when the mask asks. */
static uint8_t with_dp(uint8_t pattern, uint8_t dp, unsigned n)
{
    return (dp & SEG7_DP(n)) ? (uint8_t)(pattern | SEG7_SEG_DP) : pattern;
}

void seg7_show_hex(uint16_t value, uint8_t dp)
{
    uint8_t d[4];

    for (unsigned n = 0; n < 4; n++)
        d[n] = with_dp(font[(value >> (4 * n)) & 0xFu], dp, n);

    seg7_write(pack(d));
}

/* Pulls one decimal digit at a time with '%'/'/' by 10 (hardware DIV/REM --
 * this build is rv32im), least significant digit first, which is digit 0.
 * Leading zeros are shown: "0042", not "42", so the digits do not jump
 * sideways as the number grows. A value above 9999 saturates: the display
 * cannot show five digits, and wrapping would silently lie. */
void seg7_show_dec(uint32_t value, uint8_t dp)
{
    uint8_t d[4];

    if (value > 9999u)
        value = 9999u;

    for (unsigned n = 0; n < 4; n++) {
        d[n] = with_dp(font[value % 10u], dp, n);
        value /= 10u;
    }

    seg7_write(pack(d));
}

void seg7_show_raw(const uint8_t digits[4])
{
    seg7_write(pack(digits));
}

void seg7_clear(void)
{
    seg7_write(0);
}
