/* The library calls inside the measured code, in plain C:
 * GCC emits memcpy for structure assignments, Dhrystone calls the other two. */
#include <stddef.h>
#include <stdint.h>

void *memcpy(void *restrict d, const void *restrict s, size_t n)
{
    unsigned char *a = d;
    const unsigned char *b = s;
    if ((((uintptr_t)a | (uintptr_t)b) & 3) == 0)
        for (; n >= 4; n -= 4, a += 4, b += 4)
            *(uint32_t *)a = *(const uint32_t *)b;
    while (n--) *a++ = *b++;
    return d;
}

void *memset(void *d, int c, size_t n)
{
    unsigned char *a = d;
    while (n--) *a++ = (unsigned char)c;
    return d;
}

char *strcpy(char *restrict d, const char *restrict s)
{
    char *a = d;
    while ((*a++ = *s++)) ;
    return d;
}

int strcmp(const char *a, const char *b)
{
    while (*a && *a == *b) { a++; b++; }
    return *(const unsigned char *)a - *(const unsigned char *)b;
}
