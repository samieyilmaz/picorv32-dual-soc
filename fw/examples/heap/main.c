/* heap: malloc()/free() against the dedicated HEAP BRAM (rtl/tile.v
 * HEAP_BASE, 0x30000000, 32 KB) and printf() over the UART console -- both
 * wired up by picorv_executable()'s LIBC flag (fw/sdk/cmake/picorv-sdk.cmake) and
 * fw/sdk/picorv_soc/syscalls/syscalls.c's _sbrk()/_write().
 */

#include <stdio.h>
#include <stdlib.h>

#include "picorv_soc/picorv_soc.h"
#include "hal/uart/uart.h"

struct node {
    int value;
    struct node *next;
};

int main(void)
{
    uart_init();

    printf("heap: HEAP_BASE=0x%08lx HEAP_SIZE=0x%lx\n",
           (unsigned long)HEAP_BASE, (unsigned long)HEAP_SIZE);

    /* Build a small linked list on the heap. */
    struct node *head = NULL;
    for (int i = 0; i < 8; i++) {
        struct node *n = malloc(sizeof(*n));
        if (!n) {
            printf("heap: malloc failed at i=%d\n", i);
            break;
        }
        n->value = i * i;
        n->next = head;
        head = n;
    }

    printf("heap: list =");
    for (struct node *n = head; n; n = n->next)
        printf(" %d", n->value);
    printf("\n");

    while (head) {
        struct node *next = head->next;
        free(head);
        head = next;
    }

    /* An allocation bigger than the whole HEAP region must fail cleanly. */
    void *huge = malloc((size_t)HEAP_SIZE * 2);
    printf("heap: oversized malloc -> %s\n",
           huge ? "unexpectedly succeeded" : "NULL (out of memory), as expected");

    printf("heap: done\n");

    /* stdout is fully buffered here (libnosys' _isatty says the UART is not
     * a terminal, so newlib does not line-buffer it), and main() never
     * exits to flush it: without this nothing reaches the UART. */
    fflush(stdout);

    for (;;) {
        __asm__ volatile ("");
    }
}
