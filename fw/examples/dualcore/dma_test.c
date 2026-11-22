/* dualcore_dma: the DMA engine (rtl/dma.v) on the real SoC, run by
 * sim/tb_dual.v as mode 4. A test image, not an example to learn from.
 *
 * Core 1 owns the display (DEV_SPI, DEV_JA_GPIO) and core 0 the SD card
 * (DEV_SPI1), which is what the ownership checks of the engine need to be
 * seen at work: each core has one block it may use and one it may not.
 *
 *   core 1  A  sends a 1 KB pattern to the display by DMA (mailbox RAM -> JA
 *              TXW, paced by the TX FIFO's room), waits for the finish
 *              interrupt (IRQ8, its own channel), and lets the FIFO drain
 *              before CS drops. The testbench reads the bytes off the wire.
 *           B  starts a channel that reads SPI1's RXW -- a block its core may
 *              not use: the access must be refused, the channel must stop
 *              with ERR, and the interrupt must still arrive.
 *   core 0  H  while A runs, hammers words in the same mailbox RAM from the
 *              CPU (write, read back, compare): the DMA and two cores share
 *              the one RAM through arbiter rtl/arb3.v and nobody may lose a
 *              word.
 *           1  memory to memory, 64 words, with the interrupt (IRQ8 on core 0
 *              only: the channel is core 0's)
 *           2  a chain: channel 0 copies, then channel 1 copies the result on;
 *              only channel 1 interrupts
 *           3  a channel to JA TXW -- not core 0's: refused, ERR
 *           4  one SD block (a raw CMD17) received by DMA from SPI1's RXW into
 *              mailbox RAM, paced by the RX FIFO, and compared with the same
 *              block read again by the CPU, so it holds on any card, not only the
 *              simulation's (the CPU path itself is checked against the card
 *              model's pattern by the host test, sim/sdspi_host_test.c)
 *
 *           5  the same kind of block, but the core SLEEPS for it: IRQ 8 masked, no
 *              handler, dma_wait_sleep() (waitirq woken by the channel's finish
 *              interrupt level). The LEDs show 0x0005 while it sleeps and the
 *              testbench counts core 0's accesses to the DMA registers in that
 *              window -- a poll would make thousands, a sleep makes a handful.
 *           6  the timeout: a channel that can never run (nothing clocking SPI1's
 *              RX FIFO), waited on for 1 ms: it must come back still BUSY after
 *              about a millisecond, and abort cleanly.
 *
 * Core 0 reports on the LEDs: 0x600D, or 0xE0nn for the check that failed (core
 * 1's failures arrive as 0xE080 + its code).
 */

#include "picorv_soc.h"
#include "ipc.h"
#include "dma.h"
#include "spi.h"
#include "clock.h"
#include "delay.h"
#include "sdspi.h"

#define K_FAST_DIV   CLOCK_HALFPERIOD_DIV(SYS_CLK_HZ, 25000000u)
#define DISP_BYTES   1024u
#define PAT(i)       ((uint8_t)((i) * 7u + 3u))      /* sim/tb_dual.v checks the same */
#define SD_LBA       777u

/* everything the cores hand each other, and the DMA's buffers: mailbox RAM */
__SHARED_BSS uint32_t sh_disp[DISP_BYTES / 4u] __attribute__((aligned(4)));
__SHARED_BSS uint32_t sh_sd[128]               __attribute__((aligned(4)));
__SHARED_BSS uint32_t sh_a[64]                 __attribute__((aligned(4)));
__SHARED_BSS uint32_t sh_b[64]                 __attribute__((aligned(4)));
__SHARED_BSS uint32_t sh_c[64]                 __attribute__((aligned(4)));
__SHARED_BSS uint32_t sh_dump[4]               __attribute__((aligned(4)));
__SHARED_BSS volatile uint32_t sh_hammer[8];
__SHARED_BSS volatile uint32_t sh_c1_ready;       /* core 1 filled the pattern, DMA about to start */
__SHARED_BSS volatile uint32_t sh_c1_disp_done;   /* the display DMA finished and the FIFO drained */
__SHARED_BSS volatile uint32_t sh_c1_result;      /* 1 = core 1 passed, 0x100|n = check n failed */

/* per core (ordinary globals): which of this core's channels finished */
static volatile uint32_t irq_pending;
static volatile uint32_t irq_count;
static uint8_t g_cpu[512];                        /* private RAM: the CPU's own read of the SD block */

/* IRQ8: the finish of a channel this core started. Each core clears only its
 * own channels (core 0 uses 0 and 1, core 1 uses 2 and 3); the line is a level,
 * so an uncleared bit would re-enter at once. */
__RAMFUNC void IRQ8_IRQHandler(void)
{
    uint32_t mine = (core_id() == 0u) ? 0x3u : 0xCu;
    uint32_t p = DMA->INTR & mine;
    DMA->INTR = p;
    irq_pending |= p;
    irq_count++;
}

static int wait_irq(uint32_t mask)
{
    deadline_t d = deadline_start(50);
    while ((irq_pending & mask) != mask)
        if (deadline_expired(d))
            return 0;
    return 1;
}

/* ---- core 1 ---------------------------------------------------------------- */

static void fail1(unsigned n)
{
    sh_c1_result = 0x100u | n;
    for (;;)
        ;
}

static void core1_main(void)
{
    IRQ_EnableIRQ(IRQ8_IRQn);

    spi_init(JA.spi, 0, SPI_MODE3);
    JA.gpio->OUT_SET = 1u;                        /* DC high: data bytes */

    for (uint32_t i = 0; i < DISP_BYTES; i++)
        ((volatile uint8_t *)sh_disp)[i] = PAT(i);
    ipc_barrier();
    sh_c1_ready = 1u;

    /* A: the display, by DMA */
    spi_cs_select(JA.spi);
    irq_pending = 0;
    dma_start(2, (uint32_t)sh_disp, SPI_TXW_ADDR, DISP_BYTES / 4u,
              DMA_CTRL_SRC_INC | DMA_CTRL_TREQ(DMA_TREQ_JA_TX) | DMA_CTRL_IRQ_EN);
    if (!wait_irq(0x4u))
        fail1(1);
    uint32_t st = dma_status(2);
    if (!dma_succeeded(st) || !(st & DMA_STATUS_OWNER))
        fail1(2);
    /* the words are queued, not yet on the wire: CS may not drop until they are */
    while (spi_status(JA.spi) & SPI_STAT_BUSY)
        ;
    spi_cs_deselect(JA.spi);
    ipc_barrier();
    sh_c1_disp_done = 1u;

    /* B: SPI1 is not core 1's */
    irq_pending = 0;
    dma_start(3, SPI1_RXW_ADDR, (uint32_t)sh_dump, 4u,
              DMA_CTRL_DST_INC | DMA_CTRL_IRQ_EN);
    if (!wait_irq(0x8u))
        fail1(3);
    st = dma_status(3);
    if ((st & (DMA_STATUS_DONE | DMA_STATUS_ERR)) != DMA_STATUS_ERR)
        fail1(4);
    if (!(st & DMA_STATUS_OWNER))
        fail1(5);

    sh_c1_result = 1u;
    for (;;)
        ;
}

/* ---- core 0 ---------------------------------------------------------------- */

static void fail(unsigned n)
{
    GPIO->OUT = 0xE000u | n;
    for (;;)
        ;
}

static uint8_t xchg(uint8_t b)
{
    return spi_transfer(SPI1, b);
}

/* a raw CMD17 on SPI1 up to the data token: 0 on success */
static int sd_cmd17(uint32_t lba)
{
    spi_cs_select(SPI1);
    xchg(0xFFu);
    xchg(0x40u | 17u);
    xchg((uint8_t)(lba >> 24)); xchg((uint8_t)(lba >> 16));
    xchg((uint8_t)(lba >> 8));  xchg((uint8_t)lba);
    xchg(0x01u);
    uint8_t r = 0xFFu;
    for (int i = 0; i < 16 && (r & 0x80u); i++)
        r = xchg(0xFFu);
    if (r != 0x00u)
        return 1;
    uint8_t t = 0xFFu;
    for (int i = 0; i < 100000 && t == 0xFFu; i++)
        t = xchg(0xFFu);
    return (t == 0xFEu) ? 0 : 2;
}

int main(void)
{
    IRQ_EnableIRQ(Ebreak_IRQn);
    IRQ_EnableIRQ(BusError_IRQn);
    IRQ_EnableIRQ(BusFault_IRQn);

    static const io_owner_t owners[] = {
        { DEV_SPI,     CORE1 },
        { DEV_JA_GPIO, CORE1 },
        { DEV_SPI1,    CORE0 },
    };

    GPIO->OUT = 0x0001u;
    if (ipc_setup(owners, 3, core1_main) != IPC_OK)
        fail(1);
    IRQ_EnableIRQ(IRQ8_IRQn);

    /* H: the CPU and the DMA on the same RAM */
    while (!sh_c1_ready)
        ;
    uint32_t n = 0, bad = 0;
    while (!sh_c1_disp_done) {
        for (uint32_t k = 0; k < 8u; k++)
            sh_hammer[k] = n + k;
        for (uint32_t k = 0; k < 8u; k++)
            if (sh_hammer[k] != n + k)
                bad++;
        n++;
    }
    if (bad)
        fail(0x10);
    if (n < 20u)
        fail(0x11);                              /* the hammering did not overlap the DMA */

    GPIO->OUT = 0x0002u;

    /* 1: memory to memory, with the interrupt */
    for (uint32_t i = 0; i < 64u; i++)
        sh_a[i] = 0xA5000000u + i * 0x101u;
    irq_pending = 0;
    dma_start(0, (uint32_t)sh_a, (uint32_t)sh_b, 64u,
              DMA_CTRL_SRC_INC | DMA_CTRL_DST_INC | DMA_CTRL_IRQ_EN);
    if (!wait_irq(0x1u))
        fail(0x20);
    uint32_t st = dma_status(0);
    if (!dma_succeeded(st))
        fail(0x21);
    if (st & DMA_STATUS_OWNER)
        fail(0x22);
    for (uint32_t i = 0; i < 64u; i++)
        if (sh_b[i] != sh_a[i])
            fail(0x23);
    if (DMA->INTR & 0x1u)
        fail(0x24);                              /* the handler clears it */
    if (irq_count != 1u)
        fail(0x25);

    /* 2: a chain, channel 0 then channel 1; only channel 1 interrupts */
    for (uint32_t i = 0; i < 64u; i++) {
        sh_b[i] = 0u;
        sh_c[i] = 0u;
    }
    DMA->CH[1].SRC  = (uint32_t)sh_b;
    DMA->CH[1].DST  = (uint32_t)sh_c;
    DMA->CH[1].CNT  = 64u;
    DMA->CH[1].CTRL = DMA_CTRL_SRC_INC | DMA_CTRL_DST_INC | DMA_CTRL_IRQ_EN;   /* configured, not started */
    irq_pending = 0;
    dma_start(0, (uint32_t)sh_a, (uint32_t)sh_b, 64u,
              DMA_CTRL_SRC_INC | DMA_CTRL_DST_INC | DMA_CTRL_CHAIN_EN | DMA_CTRL_CHAIN_TO(1));
    if (!wait_irq(0x2u))
        fail(0x30);
    if (irq_pending != 0x2u)
        fail(0x31);                              /* channel 0 had no IRQ_EN */
    if (!dma_succeeded(dma_status(0)) || !dma_succeeded(dma_status(1)))
        fail(0x32);
    for (uint32_t i = 0; i < 64u; i++)
        if (sh_c[i] != sh_a[i])
            fail(0x33);

    /* 3: JA TXW is not core 0's */
    irq_pending = 0;
    dma_start(0, (uint32_t)sh_a, SPI_TXW_ADDR, 4u, DMA_CTRL_SRC_INC | DMA_CTRL_IRQ_EN);
    if (!wait_irq(0x1u))
        fail(0x40);
    st = dma_status(0);
    if ((st & (DMA_STATUS_DONE | DMA_STATUS_ERR)) != DMA_STATUS_ERR)
        fail(0x41);

    /* 4: one SD block by DMA */
    GPIO->OUT = 0x0003u;
    if (sdspi_init(K_FAST_DIV) != SDSPI_OK)
        fail(0x50);
    if (sd_cmd17(SD_LBA) != 0)
        fail(0x51);
    spi_read_start(SPI1, 512u);
    irq_pending = 0;
    dma_start(1, SPI1_RXW_ADDR, (uint32_t)sh_sd, 128u,
              DMA_CTRL_DST_INC | DMA_CTRL_TREQ(DMA_TREQ_SPI1_RX) | DMA_CTRL_IRQ_EN);
    if (!wait_irq(0x2u))
        fail(0x52);
    if (!dma_succeeded(dma_status(1)))
        fail(0x53);
    spi_read_start(SPI1, 2u);                    /* the block's two CRC bytes */
    spi_rx_wait(SPI1, 2u);
    (void)spi_read_byte(SPI1);
    (void)spi_read_byte(SPI1);
    spi_cs_deselect(SPI1);
    (void)xchg(0xFFu);
    /* the same block again, by the CPU into private RAM: the DMA's copy must be
     * identical, whatever is on the card */
    if (sdspi_read_block(SD_LBA, g_cpu) != SDSPI_OK)
        fail(0x55);
    for (uint32_t i = 0; i < 512u; i++)
        if (((volatile uint8_t *)sh_sd)[i] != g_cpu[i])
            fail(0x54);

    /* 5: the core sleeps for the DMA (no handler, IRQ 8 masked: waitirq alone) */
    IRQ_DisableIRQ(IRQ8_IRQn);
    if (sd_cmd17(SD_LBA + 1u) != 0)
        fail(0x56);
    spi_read_start(SPI1, 512u);
    dma_start(1, SPI1_RXW_ADDR, (uint32_t)sh_sd, 128u,
              DMA_CTRL_DST_INC | DMA_CTRL_TREQ(DMA_TREQ_SPI1_RX) | DMA_CTRL_IRQ_EN);
    GPIO->OUT = 0x0005u;                         /* the testbench counts DMA-register accesses while this shows */
    st = dma_wait_sleep(1, 50);
    GPIO->OUT = 0x0006u;
    if (!dma_succeeded(st))
        fail(0x57);
    if (DMA->INTR & 0x2u)
        fail(0x58);                              /* the wait acknowledged it */
    spi_read_start(SPI1, 2u);
    spi_rx_wait(SPI1, 2u);
    (void)spi_read_byte(SPI1);
    (void)spi_read_byte(SPI1);
    spi_cs_deselect(SPI1);
    (void)xchg(0xFFu);
    if (sdspi_read_block(SD_LBA + 1u, g_cpu) != SDSPI_OK)
        fail(0x59);
    for (uint32_t i = 0; i < 512u; i++)
        if (((volatile uint8_t *)sh_sd)[i] != g_cpu[i])
            fail(0x5A);

    /* 6: the timeout. Nothing is clocking SPI1's RX FIFO (no RXN), so this channel's
     * data request never comes: it stays BUSY, and the sleep must end by itself
     * after the 1 ms, still BUSY, then abort. */
    dma_start(0, SPI1_RXW_ADDR, (uint32_t)sh_dump, 4u,
              DMA_CTRL_DST_INC | DMA_CTRL_TREQ(DMA_TREQ_SPI1_RX) | DMA_CTRL_IRQ_EN);
    uint32_t tt0 = __picorv32_rdcycle();
    st = dma_wait_sleep(0, 1);
    uint32_t dt = __picorv32_rdcycle() - tt0;
    if (!(st & DMA_STATUS_BUSY))
        fail(0x5B);
    if (dt < 45000u || dt > 250000u)             /* 1 ms is 50,000 clocks */
        fail(0x5C);
    dma_abort(0);
    (void)dma_wait(0);
    dma_intr_clear(1u << 0);
    if (!(dma_status(0) & DMA_STATUS_ERR) || dma_busy(0))
        fail(0x5D);

    /* core 1's verdict */
    deadline_t d = deadline_start(200);
    while (!sh_c1_result)
        if (deadline_expired(d))
            fail(0x60);
    if (sh_c1_result != 1u)
        fail(0x80u + (sh_c1_result & 0x7Fu));

    GPIO->OUT = 0x600Du;
    for (;;)
        __asm__ volatile ("");
}
