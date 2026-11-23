/* newlib-nano syscall stubs for programs opted into LIBC
 * (picorv_executable()'s LIBC flag, picorv-sdk.cmake) -- malloc()/free()
 * and printf()/etc need these two; everything else newlib-nano might call
 * (_close, _fstat, _isatty, _lseek, _read, and on some builds _kill/
 * _getpid) is left to libnosys's own default stubs (each returns
 * -1/ENOSYS and is harmless to leave unimplemented here).
 *
 * Not linked into any program that skips LIBC (blink, seg7, switches,
 * muldiv, the bootloader): those stay fully freestanding, -nostdlib, no
 * libc, exactly as before.
 */

#include <errno.h>
#include <unistd.h>

#include "picorv_soc/picorv_soc.h"
#include "hal/uart/uart.h"

/* _heap_start/_heap_end bound the HEAP BRAM region (rtl/tile.v HEAP_BASE,
 * rtl/soc.v CORE0_HEAP_BITS; fw/sdk/picorv_soc/linker/picorv_soc.ld). Nothing else is ever
 * placed there, so a bump allocator with no free-list is enough -- free()
 * only has to satisfy newlib-nano's malloc, which never expects _sbrk() to
 * shrink the break. */
extern char _heap_start;
extern char _heap_end;

static char *heap_brk;

void *_sbrk(ptrdiff_t incr)
{
    if (!heap_brk)
        heap_brk = &_heap_start;

    char *prev = heap_brk;

    if (incr > 0 && (&_heap_end - prev) < incr) {
        errno = ENOMEM;
        return (void *)-1;
    }
    if (incr < 0 && (prev - &_heap_start) < -incr) {
        errno = ENOMEM;
        return (void *)-1;
    }

    heap_brk = prev + incr;
    return prev;
}

/* Routes stdout/stderr to the UART console (fw/sdk/hal/uart/uart.c); any
 * other fd is dropped rather than failed, since there is nothing here that
 * ever opens one. */
_ssize_t _write(int fd, const void *buf, size_t len)
{
    if (fd == STDOUT_FILENO || fd == STDERR_FILENO) {
        const char *p = buf;
        for (size_t i = 0; i < len; i++)
            uart_putc(p[i]);
    }
    return (_ssize_t)len;
}
