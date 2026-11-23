/**
 * @file seg7.h
 * @brief Raw access to the 4-digit 7-segment scanner.
 *
 * The hardware scans the four digits by itself (1 ms per digit); this driver
 * only hands it the segment pattern of each digit. What a digit looks like,
 * a hex or decimal font, decimal points, special symbols, is not decided
 * here: see seg7_display.h in fw/devices/seg7/.
 *
 * The register holds one byte per digit, digit 0 = rightmost:
 * bit 0..6 = segments A..G, bit 7 = decimal point, 1 = lit. After reset all
 * digits are dark.
 */

#ifndef SEG7_H
#define SEG7_H

#include <stdint.h>
#include "picorv_soc/picorv_soc.h"

/**
 * @brief Set the segment patterns of all four digits.
 * @param raw Four bytes, byte n = digit n (digit 0 = rightmost). See the
 *            file description for the bit layout.
 */
void seg7_write(uint32_t raw);

/**
 * @brief Read back the segment patterns last written.
 * @return Four bytes, byte n = digit n.
 */
uint32_t seg7_read(void);

#endif /* SEG7_H */
