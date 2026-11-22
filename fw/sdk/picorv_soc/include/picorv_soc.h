/* Device header for the PicoRV32 SoC in rtl/soc.v -- the one header a
 * program includes. Mirrors the memory map decoded in rtl/soc.v, which is
 * the authority; there is no mechanical check tying the two together any
 * more, so this must be kept in sync by hand.
 */

#ifndef PICORV_SOC_H
#define PICORV_SOC_H

/* Region bases. Deliberately unsuffixed, and built only out of other
 * unsuffixed constants, so the startup assembly can use them too:
 * startup_picorv_soc.S does "li t0, GPIO_BASE", and GNU as does not
 * understand a C integer suffix. */
#define FLASH_BASE    0x08000000    /* XIP window; phys 0x200000, biased in rtl/soc.v  */
#define BOOTROM_BASE  0x1FFF0000    /* boot ROM, PROGADDR_RESET -- the ISP bootloader  */
#define BRAM_BASE     0x20000000    /* rtl/bram.v: .isr_vector/.itcm, .data/.bss/stack */
#define HEAP_BASE     0x30000000    /* rtl/bram.v: dedicated second instance, heap only */
#define HEAP_SIZE     0x8000        /* 32 KB, see picorv_soc.ld's HEAP region            */
#define PERIPH_BASE   0x40000000
#define MBOX_BASE     0x60000000    /* mailbox RAM, shared by both cores: .shared/.shared_bss */
#define MBOX_SIZE     0x2000        /* 8 KB, see picorv_soc.ld's SHARED region          */

/* Where core 1 starts after reset: the stub in the last 256 bytes of the
 * boot ROM (fw/boot/bootloader.ld pins it, rtl/soc.v PROGADDR_RESET_C1). */
#define CORE1_STUB_ADDR (BOOTROM_BASE + 0x1F00)

/* The hardware ISP bootloader's decision register (rtl/bootfsm.v;
 * docs/boot-fsm-design.md). The trampoline (fw/boot/trampoline.S) reads
 * BOOTSTS_FLAG right after the FSM releases the core: 1 = jump to
 * BOOTSTS_ENTRY, 0 = park (the FSM only sets the flag after a canary
 * check proved an app is there). */
#define BOOTSTS_BASE       0x40024000u
#define BOOTSTS_FLAG_OFF   0u
#define BOOTSTS_ENTRY_OFF  4u

/* Peripherals, spaced 1 KB apart.
 *
 * Spacing is not decoding: rtl/soc.v still decodes only the real registers
 * of each block, so an unimplemented offset inside a 1 KB slot raises
 * BusFault_IRQn (IRQ 5) rather than reading zero. UART is the standing
 * example -- only DIV (+0x0) and DATA (+0x4) exist; +0x8 is reserved for a
 * future STATUS register and is deliberately left undecoded. */
#define UART_BASE     (PERIPH_BASE + 0x00000000)
#define GPIO_BASE     (PERIPH_BASE + 0x00020000)   /* LED output register */
#define SWITCH_BASE   (PERIPH_BASE + 0x00020400)
#define BUTTON_BASE   (PERIPH_BASE + 0x00020800)
#define SEG7_BASE     (PERIPH_BASE + 0x00020C00)   /* 7-segment display */
#define SPI_BASE      (PERIPH_BASE + 0x00021000)   /* SPI master, Pmod JA */
#define SPI1_BASE     (PERIPH_BASE + 0x00021400)   /* SPI master #2, Pmod JB */
#define JA_GPIO_BASE  (PERIPH_BASE + 0x00021800)   /* display DC/RST GPIO, Pmod JA */
#define I2C_BASE      (PERIPH_BASE + 0x00022000)   /* I2C master, Pmod JB top row (JB7/JB8) */
#define SPIMEM_BASE   (PERIPH_BASE + 0x00023C00)   /* flash controller config */
#define IPC_BASE      (PERIPH_BASE + 0x00030000)   /* inter-core block, 4 KB window (rtl/ipc.v) */
#define DMA_BASE      (PERIPH_BASE + 0x00040000)   /* DMA engine, 256 B window (rtl/dma.v) */

/* The IPC registers the startup assembly itself touches (the boot ROM's
 * core 1 stub, fw/boot/trampoline.S), as plain offsets for the same reason
 * as the bases above: GNU as has no C struct. IPC_TypeDef below has the whole
 * map, with static asserts tying these to it. */
#define IPC_CORE1_ENTRY_OFF  0x400
#define IPC_CORE1_RUN_OFF    0x404
#define IPC_C1_STATUS_OFF    0x408

/* The bus-fault recorder (rtl/busfault.v): an ordinary peripheral on the
 * same flat bus as everything above, with the three registers of its own
 * layout below. */
#define BUSFAULT_BASE 0xE000ED00

#ifndef __ASSEMBLER__

#include <stdint.h>
#include <stddef.h>

#define SYS_CLK_HZ    50000000u

/* Interrupt numbers == bit positions in the core's mask/pending words.
 * 0-2 are core-internal (rtl/vendor/picorv32.v localparams irq_timer,
 * irq_ebreak, irq_buserror); 3-31 are cpu_irq[31:3] in rtl/soc.v. 3, 4 and 5
 * are wired to the gpio_in blocks and the bus-fault recorder below; 6, 7 and
 * 8 are wired to the IPC block (per-core RX FIFO / doorbell) and the DMA
 * engine's finish line; 9-31 are still tied off. */
typedef enum {
    Timer_IRQn    = 0,  /* built-in one-shot timer         */
    Ebreak_IRQn   = 1,  /* EBREAK / illegal instruction    */
    /* The core's OWN misalign/bus-error fault (CATCH_MISALIGN, picorv32.v
     * irq_buserror) -- an address the CPU itself refused to present on the
     * bus, e.g. a misaligned load/store. NOT the same thing as
     * BusFault_IRQn below: that one is an address the bus accepted and
     * presented, but which decoded to nowhere. Similar names, different
     * layers -- do not confuse them when writing a handler. */
    BusError_IRQn = 2,  /* misaligned / bus error (core-internal)   */
    Switch_IRQn   = 3,  /* SWITCH gpio_in: |PEND            */
    Button_IRQn   = 4,  /* BUTTON gpio_in: |PEND            */
    /* An access that reached the bus and was NOT claimed by any decoded
     * peripheral (rtl/busfault.v, rtl/soc.v unmapped_sel) -- e.g. a load,
     * store or call through a NULL/wild pointer landing in the guard band
     * below FLASH_BASE, or any other stray address. See BusError_IRQn
     * above for how this differs from the core's own fault line. */
    BusFault_IRQn = 5,  /* BUSFAULT recorder: |PEND          */
    IRQ6_IRQn     = 6,  /* IPC: this core's RX FIFO not empty */
    IRQ7_IRQn     = 7,  /* IPC: doorbell                      */
    IRQ8_IRQn     = 8,  /* DMA: a channel's finish (INTR)     */
    IRQ9_IRQn     = 9,  /* 9-31 are still tied off            */
    IRQ10_IRQn    = 10,
    IRQ11_IRQn    = 11,
    IRQ12_IRQn    = 12,
    IRQ13_IRQn    = 13,
    IRQ14_IRQn    = 14,
    IRQ15_IRQn    = 15,
    IRQ16_IRQn    = 16,
    IRQ17_IRQn    = 17,
    IRQ18_IRQn    = 18,
    IRQ19_IRQn    = 19,
    IRQ20_IRQn    = 20,
    IRQ21_IRQn    = 21,
    IRQ22_IRQn    = 22,
    IRQ23_IRQn    = 23,
    IRQ24_IRQn    = 24,
    IRQ25_IRQn    = 25,
    IRQ26_IRQn    = 26,
    IRQ27_IRQn    = 27,
    IRQ28_IRQn    = 28,
    IRQ29_IRQn    = 29,
    IRQ30_IRQn    = 30,
    IRQ31_IRQn    = 31,
} IRQn_Type;

/* Peripheral registers. */
typedef struct {
    volatile uint32_t CFG;      /* SPIMEM_BASE  quad/DDR/dummy-cycle enable */
} SPIMEM_TypeDef;

/* +0x8 (STATUS) is reserved but intentionally not part of this struct: it is
 * not decoded in rtl/soc.v, so a read or write there raises BusFault_IRQn
 * (IRQ 5) rather than silently returning zero. Add it here only once soc.v
 * actually decodes it. */
typedef struct {
    volatile uint32_t DIV;      /* +0x0  clock divider, SYS_CLK_HZ / baud */
    volatile uint32_t DATA;     /* +0x4  write: transmit one byte */
} UART_TypeDef;

/* One plain output register, direct levels, no side effects -- matches
 * rtl/gpio_out.v, which both instances below are built from. GPIO_BASE
 * (bits [15:0] -> LD0..LD15) is the original instance; JA_GPIO_BASE
 * (bits [1:0] only -- see DISP_GPIO_* below, reached as JA.gpio) reuses
 * the same struct shape for a display's DC/RST control pins.
 *
 * OUT_SET / OUT_CLR / OUT_XOR change only the bits you write, in one bus
 * write (OUT |= v, OUT &= ~v, OUT ^= v, done in hardware), so a bit can be
 * changed without the read-modify-write of `OUT |= v` -- the one that loses
 * a bit if the other core changes a different one of the same block in
 * between. Reading any of the four returns OUT. */
typedef struct {
    volatile uint32_t OUT;      /* +0x0  RW  the pins; a write replaces them */
    volatile uint32_t OUT_SET;  /* +0x4  WO  OUT |=  value */
    volatile uint32_t OUT_CLR;  /* +0x8  WO  OUT &= ~value */
    volatile uint32_t OUT_XOR;  /* +0xC  WO  OUT ^=  value */
} GPIO_TypeDef;

/* SEG7: the 4-digit multiplexed 7-segment display (rtl/seg7.v). A single
 * register holds everything; the scan/decode/multiplexing runs in
 * hardware, so firmware never has to race the display. Bits [31:20] do
 * not exist: they read 0 and writes there are ignored. See seg7.h for the
 * driver. */
typedef struct {
    volatile uint32_t DATA;     /* +0x0  RW  [15:0] hex digits (digit 0 = rightmost),
                                           [19:16] decimal points, 1 = lit */
} SEG7_TypeDef;

/* SPI: memory-mapped SPI master on Pmod JA (rtl/spi_master.v), unrelated to
 * SPIMEM below (that one is wired dedicated to the onboard boot flash).
 * CPOL/CPHA/CS only -- see SPI_CTRL_* below; a display's DC/RST control
 * pins are NOT here, they are plain GPIO on JA_GPIO below (see
 * DISP_GPIO_* and spi.h/gpio_out.h) -- JA below bundles both as one
 * handle (JA.spi/JA.gpio) since Pmod JA never has anything else plugged
 * into it. CS is a plain software-managed bit. A
 * DATA write blocks (stalls the bus) for the whole 8-bit transfer, the
 * same contract UART_TypeDef's DATA has for transmit. The block also has
 * a FIFO/burst path (TXW/RXN/RXW, see spi.h) for the hot display and SD
 * block loops; a DATA read pops one byte off the burst path's RX FIFO
 * when it has one and falls back to the last byte shifted in otherwise,
 * which is the only case the byte path ever hits. See spi.h for the
 * driver.
 *
 * SPI1 (SPI1_BASE, Pmod JB) is a second, independent instance of the same
 * rtl/spi_master.v block and shares this same struct layout -- see SPI1
 * below. Pmod JB has no GPIO instance of its own (no second display), so
 * SPI1 is only ever used for the SD card (fw/devices/sdspi/sdspi.h). */
typedef struct {
    volatile uint32_t DIV;      /* +0x0  RW  SCK = SYS_CLK_HZ / (2*(DIV+1)) */
    volatile uint32_t CTRL;     /* +0x4  RW  SPI_CTRL_* bits below */
    volatile uint32_t DATA;     /* +0x8  RW  write: transfer a byte (blocks);
                                           read: pop 1 off the RX FIFO, else
                                           the last byte shifted in */
    volatile uint32_t STAT;     /* +0xC  RO  SPI_STAT_* bits below */
    volatile uint32_t TXW;      /* +0x10 W   queue 4 bytes, [7:0] first;
                                           the store stalls until queued */
    volatile uint32_t RXN;      /* +0x14 W   clock N more bytes in (MOSI
                                           0xFF), clears the RX FIFO first */
    volatile uint32_t RXW;      /* +0x18 R   pop 4 bytes, first in [7:0];
                                           the load stalls until 4 queued */
} SPI_TypeDef;

/* I2C: memory-mapped I2C master on Pmod JB's top row (rtl/i2c_master.v),
 * unrelated to SPI1 above (Pmod JB's bottom row, SD card only). A CTRL
 * write (START/STOP) and a DATA access (write or read) both block the bus
 * until the real I2C-bus action they request is complete -- see I2C_CTRL_*
 * below and i2c.h for the driver. */
typedef struct {
    volatile uint32_t DIV;      /* +0x0  RW  see i2c.h for the DIV formula */
    volatile uint32_t CTRL;     /* +0x4  RW  I2C_CTRL_* bits below */
    volatile uint32_t DATA;     /* +0x8  RW  write: transmit a byte (blocks);
                                           read: receive a byte (blocks) */
} I2C_TypeDef;

/* IPC: the inter-core block (rtl/ipc.v), reached by both cores through its
 * own arbiter. The map is sparse and grouped by function, so the gaps are
 * explicit padding; the static asserts below the struct pin every offset to
 * the hardware's. ACCESS[] has the 10 entries the hardware implements.
 * Reads of an offset that is no register, and a write by the wrong core to a
 * core0-only register, are acknowledged like an unmapped access (read 0,
 * write dropped) and recorded in the requesting core's BUSFAULT -- see
 * rtl/ipc.v. ipc.h has the driver-level wrappers. */
typedef struct {
    volatile uint32_t CORE_ID;       /* +0x000 RO   0 or 1: the core reading it */
    uint32_t          _r0[63];
    volatile uint32_t LOCK[16];      /* +0x100 R/W  read: 1 = acquired by this read, 0 = held; write: release */
    volatile uint32_t LOCK_STATUS;   /* +0x140 RO   bit n = lock n held */
    volatile uint32_t LOCK_OWNER;    /* +0x144 RO   bit n = owner of lock n (0 while free) */
    volatile uint32_t LOCK_ERR;      /* +0x148 RW1C bit n = lock n released by a core that did not hold it */
    uint32_t          _r1[45];
    volatile uint32_t FIFO_ST;       /* +0x200 RO/W1C IPC_FIFO_* bits */
    volatile uint32_t FIFO_WR;       /* +0x204 WO   push to the OTHER core's RX FIFO */
    volatile uint32_t FIFO_RD;       /* +0x208 RO   pop from MY RX FIFO */
    volatile uint32_t FIFO_IE;       /* +0x20C RW   bit 0: IRQ 6 (RX FIFO not empty) enable */
    uint32_t          _r2[60];
    volatile uint32_t DB_SET;        /* +0x300 WO   OR the mask into the OTHER core's DB_PEND */
    volatile uint32_t DB_PEND;       /* +0x304 RO/W1C my pending doorbell bits */
    volatile uint32_t DB_IE;         /* +0x308 RW   doorbell IRQ mask: IRQ 7 = |(DB_PEND & DB_IE) */
    uint32_t          _r3[61];
    volatile uint32_t CORE1_ENTRY;   /* +0x400 RW   core 0 only: where core 1 jumps after its stub */
    volatile uint32_t CORE1_RUN;     /* +0x404 RW   core 0 only: IPC_RUN_* bits */
    volatile uint32_t C1_STATUS;     /* +0x408 RW   core 1 writes only: IPC_C1_STARTED; reads 0 while core 1 is held */
    uint32_t          _r4[61];
    volatile uint32_t IRQ_ROUTE;     /* +0x500 RW   core 0 only, frozen by ACCESS_LOCK: bits 1:0 switch (IRQ 3), 3:2 button (IRQ 4), each {core 1, core 0} */
    uint32_t          _r5[63];
    volatile uint32_t ACCESS[10];    /* +0x600 RW   core 0 only, frozen by ACCESS_LOCK: bits 1:0 {core 1, core 0} may use peripheral d (ipc.h DEV_*) */
    uint32_t          _r6[22];
    volatile uint32_t ACCESS_LOCK;   /* +0x680 RW   core 0 only, write 1: sticky until reset */
} IPC_TypeDef;

_Static_assert(offsetof(GPIO_TypeDef, OUT_SET) == 0x4, "GPIO OUT_SET offset");
_Static_assert(offsetof(GPIO_TypeDef, OUT_CLR) == 0x8, "GPIO OUT_CLR offset");
_Static_assert(offsetof(GPIO_TypeDef, OUT_XOR) == 0xC, "GPIO OUT_XOR offset");

_Static_assert(offsetof(IPC_TypeDef, LOCK)        == 0x100, "IPC LOCK offset");
_Static_assert(offsetof(IPC_TypeDef, LOCK_ERR)    == 0x148, "IPC LOCK_ERR offset");
_Static_assert(offsetof(IPC_TypeDef, FIFO_ST)     == 0x200, "IPC FIFO_ST offset");
_Static_assert(offsetof(IPC_TypeDef, FIFO_IE)     == 0x20C, "IPC FIFO_IE offset");
_Static_assert(offsetof(IPC_TypeDef, DB_SET)      == 0x300, "IPC DB_SET offset");
_Static_assert(offsetof(IPC_TypeDef, DB_IE)       == 0x308, "IPC DB_IE offset");
_Static_assert(offsetof(IPC_TypeDef, CORE1_ENTRY) == IPC_CORE1_ENTRY_OFF, "IPC CORE1_ENTRY offset");
_Static_assert(offsetof(IPC_TypeDef, CORE1_RUN)   == IPC_CORE1_RUN_OFF,   "IPC CORE1_RUN offset");
_Static_assert(offsetof(IPC_TypeDef, C1_STATUS)   == IPC_C1_STATUS_OFF,   "IPC C1_STATUS offset");
_Static_assert(offsetof(IPC_TypeDef, IRQ_ROUTE)   == 0x500, "IPC IRQ_ROUTE offset");
_Static_assert(offsetof(IPC_TypeDef, ACCESS)      == 0x600, "IPC ACCESS offset");
_Static_assert(offsetof(IPC_TypeDef, ACCESS_LOCK) == 0x680, "IPC ACCESS_LOCK offset");

/* SWITCH (16 pins) and BUTTON (4 pins): two
 * instances of the same gpio_in block. DATA is the debounced level, CFG
 * holds 2 bits per pin (see GPIOIN_EDGE_* below), PEND is a sticky
 * write-1-to-clear edge flag whose OR drives the block's IRQ line. The
 * line is level-sensitive (rtl/soc.v LATCHED_IRQ), so a handler must
 * clear the bits it services -- see fw/sdk/hal/gpio_in.h. */
typedef struct {
    volatile uint32_t DATA;     /* +0x0  RO     debounced pin levels, 1 = on/pressed */
    volatile uint32_t CFG;      /* +0x4  RW     2 bits/pin: CFG[2n]=rising, CFG[2n+1]=falling */
    volatile uint32_t PEND;     /* +0x8  RW1C   sticky edge flag per pin */
} GPIOIN_TypeDef;

/* BUSFAULT: latches the first bus access that landed on no
 * decoded peripheral (rtl/busfault.v). ADDR/INFO hold that first access
 * only -- see BUSFAULT_PEND_OVFL below for what happens to a second one.
 * The block's IRQ line is level-sensitive (rtl/soc.v LATCHED_IRQ), same as
 * SWITCH/BUTTON: a handler must clear PEND before returning. */
typedef struct {
    volatile uint32_t ADDR;     /* +0x0  RO     the faulting address */
    volatile uint32_t INFO;     /* +0x4  RO     BUSFAULT_INFO_* flags for that access */
    volatile uint32_t PEND;     /* +0x8  RW1C   BUSFAULT_PEND_* sticky flags */
} BUSFAULT_TypeDef;

/* DMA: a general-purpose engine with four channels (rtl/dma.v, docs/dma-design.md).
 * It moves 32-bit words from SRC to DST, optionally paced by a peripheral's data
 * request (DMA_CTRL_TREQ), and reaches only the two SPI blocks' registers and the
 * mailbox RAM (MBOX_BASE) -- never a core's private RAM or the flash, so a buffer
 * it is to fill or drain must be in .shared/.shared_bss. Channel n's registers
 * are at 0x20*n; INTR and ACTIVE follow the four channels. Configuration
 * (SRC/DST/CNT and everything in CTRL but START/ABORT) is accepted only while the
 * channel is idle. A channel acts for the core that wrote START (STATUS.OWNER),
 * with that core's peripheral ownership, and its finish interrupt (IRQ8_IRQn) goes
 * to that core. See dma.h for the driver. */
typedef struct {
    volatile uint32_t SRC;      /* +0x00 RW  source address, word aligned */
    volatile uint32_t DST;      /* +0x04 RW  destination address, word aligned */
    volatile uint32_t CNT;      /* +0x08 RW  words to move; reads the words still to go */
    volatile uint32_t CTRL;     /* +0x0C RW  DMA_CTRL_* bits below */
    volatile uint32_t STATUS;   /* +0x10 RO  DMA_STATUS_* bits below */
    uint32_t          _pad[3];  /* channels are 0x20 apart */
} DMA_Channel_TypeDef;

typedef struct {
    DMA_Channel_TypeDef CH[4];
    volatile uint32_t INTR;     /* +0x80 RW1C bit n: channel n finished with DMA_CTRL_IRQ_EN set */
    volatile uint32_t ACTIVE;   /* +0x84 RO   bit n: channel n is running */
} DMA_TypeDef;

#define DMA_NCHANNELS     4u

/* DMA_Channel->CTRL */
#define DMA_CTRL_START    (1u << 0)    /* write 1: begin (reads 0) */
#define DMA_CTRL_SRC_INC  (1u << 1)    /* SRC += 4 after each word */
#define DMA_CTRL_DST_INC  (1u << 2)    /* DST += 4 after each word */
#define DMA_CTRL_TREQ(n)  ((uint32_t)(n) << 3)   /* pacing, one of DMA_TREQ_* */
#define DMA_CTRL_IRQ_EN   (1u << 6)    /* raise IRQ8_IRQn on the starting core when it finishes */
#define DMA_CTRL_CHAIN_EN (1u << 7)    /* on a clean finish, start channel DMA_CTRL_CHAIN_TO */
#define DMA_CTRL_CHAIN_TO(n) ((uint32_t)(n) << 8)
#define DMA_CTRL_ABORT    (1u << 11)   /* write 1 while running: stop at the next word boundary */

/* DMA_CTRL_TREQ values: which peripheral FIFO paces the channel. The SPI blocks
 * raise TX room only when a whole TXW word fits and RX ready only when a whole
 * RXW word is queued; while a channel is using a FIFO nothing else may. */
#define DMA_TREQ_NONE     0u           /* never wait: memory to memory */
#define DMA_TREQ_JA_TX    1u           /* JA SPI TXW has room */
#define DMA_TREQ_JA_RX    2u           /* JA SPI RXW holds a word */
#define DMA_TREQ_SPI1_TX  3u           /* SPI1 TXW has room */
#define DMA_TREQ_SPI1_RX  4u           /* SPI1 RXW holds a word */

/* DMA_Channel->STATUS. DONE and ERR stay until the channel is started again. */
#define DMA_STATUS_BUSY   (1u << 0)
#define DMA_STATUS_DONE   (1u << 1)    /* every word moved */
#define DMA_STATUS_ERR    (1u << 2)    /* an access was refused (not the core's to make), or aborted */
#define DMA_STATUS_OWNER  (1u << 8)    /* 1 = started by core 1 */

_Static_assert(sizeof(DMA_Channel_TypeDef) == 0x20, "DMA channels are 0x20 apart (rtl/dma.v)");
_Static_assert(offsetof(DMA_TypeDef, INTR)   == 0x80, "DMA INTR offset (rtl/dma.v)");
_Static_assert(offsetof(DMA_TypeDef, ACTIVE) == 0x84, "DMA ACTIVE offset (rtl/dma.v)");
_Static_assert(offsetof(SPI_TypeDef, TXW) == 0x10 && offsetof(SPI_TypeDef, RXW) == 0x18,
               "SPI TXW/RXW offsets: the DMA addresses them directly (rtl/soc.v)");

/* The addresses a channel is pointed at to move data through an SPI block's FIFO
 * (the registers are fixed addresses, so such a channel does not set the matching
 * DMA_CTRL_*_INC): TXW to send, RXW to receive. */
#define SPI_TXW_ADDR      (SPI_BASE  + offsetof(SPI_TypeDef, TXW))
#define SPI_RXW_ADDR      (SPI_BASE  + offsetof(SPI_TypeDef, RXW))
#define SPI1_TXW_ADDR     (SPI1_BASE + offsetof(SPI_TypeDef, TXW))
#define SPI1_RXW_ADDR     (SPI1_BASE + offsetof(SPI_TypeDef, RXW))

#define SPIMEM        ((SPIMEM_TypeDef *)SPIMEM_BASE)
#define UART          ((UART_TypeDef *)UART_BASE)
#define GPIO          ((GPIO_TypeDef *)GPIO_BASE)
#define SWITCH        ((GPIOIN_TypeDef *)SWITCH_BASE)
#define BUTTON        ((GPIOIN_TypeDef *)BUTTON_BASE)
#define SEG7          ((SEG7_TypeDef *)SEG7_BASE)
#define SPI1          ((SPI_TypeDef *)SPI1_BASE)
#define I2C           ((I2C_TypeDef *)I2C_BASE)
#define BUSFAULT      ((BUSFAULT_TypeDef *)BUSFAULT_BASE)
#define IPC           ((IPC_TypeDef *)IPC_BASE)
#define DMA           ((DMA_TypeDef *)DMA_BASE)

/* Pmod JA is fully committed to one display: SPI (SPI_BASE, CPOL/CPHA/CS/
 * DATA) and the display's GPIO (JA_GPIO_BASE, DC/RST) are still two
 * separate hardware blocks at their own bases -- rtl/soc.v decodes them
 * exactly as it always has, nothing to merge there -- but with nothing
 * else ever plugged into JA, there is no reason to keep threading them
 * through software as two unrelated peripherals either. JA bundles both
 * pointers as one handle instead of exposing SPI_BASE/JA_GPIO_BASE
 * separately. */
typedef struct {
    SPI_TypeDef  *const spi;    /* SPI_BASE:     CPOL/CPHA/CS + DATA, see spi.h */
    GPIO_TypeDef *const gpio;   /* JA_GPIO_BASE: DC/RST, see DISP_GPIO_* + gpio_out.h */
} JA_TypeDef;

/* A compound literal, not a stored object: JA.spi/JA.gpio evaluate to the
 * same two pointers SPI/JA_GPIO used to be, without leaving an unused
 * static instance behind in every other .c file that only pulls in this
 * header for something unrelated. */
#define JA ((JA_TypeDef){ (SPI_TypeDef *)SPI_BASE, (GPIO_TypeDef *)JA_GPIO_BASE })

/* SPIMEM->CFG bit layout (rtl/vendor/spimemio.v cfgreg_do/config_* regs).
 * Bit 31 (EN) picks the mode: 1 = spimemio drives the bus itself (normal,
 * memory-mapped XIP through the flash window); 0 = "bitbang" -- software
 * drives csb/clk/do directly and cfgreg_do reads back the live io_di pins
 * in bits [3:0]. rtl/bootfsm.v is the only user: it never touches
 * the flash window (FLASH_BASE, 2 MB) and instead bitbangs single-lane
 * SPI mode 0 through this register (IO0 = MOSI, IO1 = MISO), so it can
 * erase/program the app region without spimemio's own XIP state machine --
 * or the flash_cache in front of it -- ever seeing a write. Every write to
 * CFG also asserts spimemio's softreset; harmless while EN=0. */
#define SPIMEM_CFG_EN   (1u << 31)  /* 1 = spimemio memory-mapped mode, 0 = bitbang */
#define SPIMEM_CFG_OE0  (1u << 8)   /* drive IO0 (MOSI) as an output */
#define SPIMEM_CFG_CSB  (1u << 5)   /* chip select, active low: 0 = selected */
#define SPIMEM_CFG_CLK  (1u << 4)   /* SPI clock; idles low in mode 0 */
#define SPIMEM_CFG_DO0  (1u << 0)   /* MOSI data bit, valid while OE0 is set */
#define SPIMEM_CFG_DI1  (1u << 1)   /* MISO: bit 1 of the live io_di readback */

/* CPU address of the app image's Reset_Handler (the .boot pin in
 * fw/sdk/picorv_soc/linker/picorv_soc.ld, inside the flash window).
 * The hardware bootloader (rtl/bootfsm.v) releases the core here after a
 * successful 'G' or
 * an unsynced timeout. Not the CPU's reset vector -- that is BOOTROM_BASE,
 * the boot ROM. Must be kept in sync by hand with the selected app's own
 * Reset_Handler address -- there is no mechanical check tying them together
 * any more. */
#define APP_ENTRY_ADDR  (FLASH_BASE + 0x1000)

/* BUTTON bit assignment: bit 0 = U, 1 = L, 2 = R, 3 = D. */
#define BTN_U         (1u << 0)
#define BTN_L         (1u << 1)
#define BTN_R         (1u << 2)
#define BTN_D         (1u << 3)

/* SEG7->DATA decimal-point bit for digit n (0 = rightmost), 1 = lit. */
#define SEG7_DP(n)    (1u << (16 + (n)))

/* SPI->CTRL bit layout (rtl/spi_master.v). CPOL/CPHA pick the standard SPI
 * mode 0-3; CS is a plain software-managed chip-select bit -- 1 asserts it
 * (drives the Pmod JA/JB pin low), 0 deasserts it. Bits above 2 read 0 --
 * an attached display's DC/RST pins are not part of this register any
 * more, see DISP_GPIO_* below. */
#define SPI_CTRL_CPOL (1u << 0)
#define SPI_CTRL_CPHA (1u << 1)
#define SPI_CTRL_CS   (1u << 2)

/* SPI->STAT bit/field layout (rtl/spi_master.v). BUSY covers everything
 * that could still put a byte on the wire: the engine mid-shift, a TXW
 * word still queued, an RXN count outstanding -- the test before
 * dropping CS (a deselect with bytes still queued would truncate the
 * transfer) and before switching a window back to the byte path, whose
 * writes would otherwise queue behind the burst path's stream (see
 * spi.h). The counts are bytes, not words: RXCNT is how a sub-word tail
 * (the SD block's 2-byte CRC) is awaited before popping it with DATA
 * reads -- an RXW there would block forever, see spi.h. */
#define SPI_STAT_BUSY        (1u << 0)
#define SPI_STAT_TXCNT_MASK  (0xFFu << 8)
#define SPI_STAT_RXCNT_MASK  (0xFFu << 16)

/* I2C->CTRL bit layout (rtl/i2c_master.v). START/STOP are self-clearing
 * pulses -- write 1 to issue the condition, the write blocks until it is
 * on the bus, and CTRL always reads 0 back for these two bits. NACK is a
 * plain level: set it ahead of the last I2C->DATA read of a multi-byte
 * read so that read drives a NACK instead of an ACK. RXACK is read-only,
 * latched after every I2C->DATA *write* completes. Bits above 3 read 0. */
#define I2C_CTRL_START (1u << 0)
#define I2C_CTRL_STOP  (1u << 1)
#define I2C_CTRL_NACK  (1u << 2)
#define I2C_CTRL_RXACK (1u << 3)

/* JA_GPIO->OUT bit layout (rtl/gpio_out.v): plain GPIO for an attached
 * display's control pins (e.g. ST7789), riding on Pmod JA's top row --
 * direct levels, no inversion, unrelated to SPI's CPOL/CPHA/CS above.
 * Bits above 1 read 0. */
#define DISP_GPIO_DC  (1u << 0)
#define DISP_GPIO_RST (1u << 1)

/* Per-pin CFG edge modes, 2 bits each: bit0 = rising, bit1 = falling. */
#define GPIOIN_EDGE_NONE    0u
#define GPIOIN_EDGE_RISING  1u
#define GPIOIN_EDGE_FALLING 2u
#define GPIOIN_EDGE_BOTH    3u

/* IPC->FIFO_ST bits (all "mine": this core's RX FIFO, the other core's RX
 * FIFO for TX_RDY). TX_OVF and RX_UDF are sticky, write 1 to clear. */
#define IPC_FIFO_RX_VLD   (1u << 0)    /* my RX FIFO holds data */
#define IPC_FIFO_TX_RDY   (1u << 1)    /* the other core's RX FIFO is not full */
#define IPC_FIFO_TX_OVF   (1u << 2)    /* pushed while full (word dropped) */
#define IPC_FIFO_RX_UDF   (1u << 3)    /* popped while empty (read 0) */
#define IPC_FIFO_RX_LVL(st) (((st) >> 8) & 0x3Fu)   /* words in my RX FIFO, 0..32 */

/* IPC->CORE1_RUN: bit 0 is written, bit 1 is read-only. A stop request
 * (writing 0 while core 1 runs) takes effect only once core 1 has no
 * peripheral access in flight; until then bit 1 reads 1 and bit 0 reads 0 --
 * see rtl/ipc.v, "Stopping core 1", and ipc.h's core1_stop(). */
#define IPC_RUN           (1u << 0)    /* 1 = core 1 released */
#define IPC_RUN_STOPPING  (1u << 1)    /* a stop is pending: core 1 is finishing an access */

/* IPC->C1_STATUS: written by core 1's boot-ROM stub. */
#define IPC_C1_STARTED    (1u << 0)

/* BUSFAULT->INFO bit layout: which kind of access faulted. */
#define BUSFAULT_INFO_WRITE (1u << 0)  /* the access was a write (mem_wstrb != 0) */
#define BUSFAULT_INFO_INSTR (1u << 1)  /* the access was an instruction fetch */

/* BUSFAULT->PEND bit layout (RW1C). */
#define BUSFAULT_PEND_FAULT (1u << 0)  /* a fault is recorded; ADDR/INFO are valid */
#define BUSFAULT_PEND_OVFL  (1u << 1)  /* another fault arrived while FAULT was set (ADDR/INFO NOT updated for it) */

/* Handlers the vector table binds by name. Each is weak in
 * irq_picorv_soc.c; a program overrides one by defining it. IRQ6..IRQ31
 * follow the same IRQ<n>_IRQHandler pattern. */
void Timer_IRQHandler(void);
void Ebreak_IRQHandler(void);
void BusError_IRQHandler(void);
void Switch_IRQHandler(void);
void Button_IRQHandler(void);
void BusFault_IRQHandler(void);

/* The defaults those weak names alias: Default_Handler counts and returns,
 * Fault_Handler reports over the UART and parks. */
void Default_Handler(void);
void Fault_Handler(void);

#endif /* !__ASSEMBLER__ */

#include "core_picorv32.h"

#ifndef __ASSEMBLER__
#include "system_picorv_soc.h"
#endif

#endif /* PICORV_SOC_H */
