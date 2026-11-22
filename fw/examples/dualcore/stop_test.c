/* dualcore_stop: stopping core 1 in the middle of a peripheral transfer. A
 * test image, not an example to learn from; it is built next to the
 * dualcore example because it uses the same pieces, and sim/tb_dual.v (make
 * simdual) runs it on the real SoC.
 *
 * Core 1 writes SPI (Pmod JA) data bytes back to back at a slow clock, so it is
 * stalled inside a data write nearly all of the time. Core 0 stops it, then at
 * once sends one byte of its own to the same SPI block. The SoC lets core 1
 * finish the byte in flight before it holds it (rtl/ipc.v, "Stopping core 1"),
 * so core 0's byte is not answered by the abandoned transfer's completion and
 * really goes out: the bytes on MOSI are core 1's 0x3C, whole, then core 0's
 * 0xA5 as the last one. Without that handshake the orphaned byte completes
 * under core 0's write, which is acknowledged without being sent, and the
 * 0xA5 never appears.
 *
 * The stop and the byte are in one __RAMFUNC, executed from BRAM: from flash,
 * a cache miss between them (~500 clocks each) could let the abandoned byte
 * finish before core 0's write arrived, and the test would pass without the
 * handshake. Here core 0's write follows the stop within a few dozen clocks,
 * while a byte takes thousands.
 *
 * Core 0 reports on the LEDs: 0x600D when core1_stop() succeeded and the byte
 * was sent, 0xE0nn otherwise. The testbench checks the wire.
 */

#include "picorv_soc.h"
#include "ipc.h"

#define CORE1_BYTE  0x3Cu
#define CORE0_BYTE  0xA5u
#define SPI_DIV_SLOW 200u    /* SCK = 50 MHz / (2 * 201): a byte takes ~64 us (3216 clocks) */

static void core1_main(void)
{
    for (;;)
        JA.spi->DATA = CORE1_BYTE;
}

static void fail(unsigned n)
{
    GPIO->OUT = 0xE000u | n;
    for (;;)
        ;
}

/* Stop core 1 and send core 0's byte, back to back from BRAM. Returns 0 or
 * the number of the check that failed. */
__RAMFUNC static unsigned stop_and_send(void)
{
    if (core1_stop() != IPC_OK)
        return 2;
    if (IPC->CORE1_RUN != 0)
        return 3;

    JA.spi->DATA = CORE0_BYTE;            /* must really be sent */
    return 0;
}

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    JA.spi->DIV = SPI_DIV_SLOW;

    /* Both cores use the same SPI block, so it is SHARED: each access of
     * either takes its turn at the block's arbiter. */
    static const io_owner_t owners[] = { { DEV_SPI, SHARED } };

    GPIO->OUT = 0x0001u;
    if (ipc_setup(owners, 1, core1_main) != IPC_OK)
        fail(1);

    /* Let core 1 get into the middle of a byte, then stop it. */
    deadline_t d = deadline_start(1);
    while (!deadline_expired(d))
        ;
    unsigned r = stop_and_send();
    if (r != 0)
        fail(r);

    GPIO->OUT = 0x600Du;
    for (;;)
        __asm__ volatile ("");
}
