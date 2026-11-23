/**
 * @file seg7_display.h
 * @brief What to show on the 4-digit 7-segment display: hex, decimal and
 *        custom symbols.
 *
 * Built on the raw scanner driver (hal/seg7/seg7.h). The hardware keeps the
 * display scanning by itself, so one call here is the whole update: no
 * refresh loop and no timer tick. Digit 0 is the rightmost digit.
 */

#ifndef SEG7_DISPLAY_H
#define SEG7_DISPLAY_H

#include <stdint.h>

/** @name Segment bits for seg7_show_raw()
 *  Combine them to draw your own symbol, e.g. `SEG7_SEG_G` is a dash. @{ */
#define SEG7_SEG_A   (1u << 0)
#define SEG7_SEG_B   (1u << 1)
#define SEG7_SEG_C   (1u << 2)
#define SEG7_SEG_D   (1u << 3)
#define SEG7_SEG_E   (1u << 4)
#define SEG7_SEG_F   (1u << 5)
#define SEG7_SEG_G   (1u << 6)
#define SEG7_SEG_DP  (1u << 7)   /**< Decimal point of the digit. */
/** @} */

/** Decimal-point mask bit for digit @p n (0 = rightmost), for the `dp`
 *  argument of seg7_show_hex() and seg7_show_dec(). */
#define SEG7_DP(n)   (1u << (n))

/**
 * @brief Show a 16-bit value as four hex digits.
 * @param value Value to show; nibbles above 9 show as A-F.
 * @param dp    Mask of the decimal points to light, bit n = digit n. Use
 *              SEG7_DP(n), e.g. `SEG7_DP(1) | SEG7_DP(3)`.
 */
void seg7_show_hex(uint16_t value, uint8_t dp);

/**
 * @brief Show a number in decimal.
 * @param value Value 0..9999. Larger values show 9999 (four digits cannot
 *              show more, and wrapping would show a wrong number).
 * @param dp    Decimal-point mask, as for seg7_show_hex().
 */
void seg7_show_dec(uint32_t value, uint8_t dp);

/**
 * @brief Show your own segment patterns.
 * @param digits Four bytes, `digits[0]` = rightmost digit, each built from
 *               the SEG7_SEG_* bits (include SEG7_SEG_DP for its point).
 */
void seg7_show_raw(const uint8_t digits[4]);

/** @brief Turn every digit off. */
void seg7_clear(void);

#endif /* SEG7_DISPLAY_H */
