/**
 * @file picorv_soc.h
 * @brief Device header for the PicoRV32 SoC: the one header a program includes.
 *
 * Memory map, peripheral register layouts, bit definitions and interrupt
 * numbers. The memory map decoded in `rtl/soc/soc.v` is the authority; this file
 * is kept in sync with it by hand (see docs/memory-map.md for the full table).
 *
 * Peripherals are normally used through the drivers in `hal/`. Use the
 * register structures here directly only when a driver does not cover what you
 * need.
 */

#ifndef PICORV_SOC_H
#define PICORV_SOC_H

/* Region bases. Deliberately unsuffixed, and built only out of other
 * unsuffixed constants, so the startup assembly can use them too:
 * startup.S does "li t0, LED_BASE", and GNU as does not
 * understand a C integer suffix. */

/** @name Memory regions @{ */
#define FLASH_BASE    0x08000000    /**< Flash window, 2 MB, read-only, executed in place. */
#define BOOTROM_BASE  0x1FFF0000    /**< Boot ROM (the reset vector). */
#define BRAM_BASE     0x20000000    /**< Block RAM: IRQ header, `.data`, `.bss`, stack. */
#define HEAP_BASE     0x30000000    /**< Heap RAM, a separate block dedicated to the heap. */
#define HEAP_SIZE     0x8000        /**< Heap RAM size: 32 KB. */
#define PERIPH_BASE   0x40000000    /**< Start of the peripheral space. */
#define MBOX_BASE     0x60000000    /**< Mailbox RAM, the one memory both cores share. */
#define MBOX_SIZE     0x2000        /**< Mailbox RAM size: 8 KB. */
/** @} */

/** Where core 1 starts after reset: the stub in the last 256 bytes of the boot ROM. */
#define CORE1_STUB_ADDR (BOOTROM_BASE + 0x1F00)

/** @name Boot decision register
 *  Written by the hardware bootloader, read by the boot ROM trampoline right
 *  after it releases core 0: flag 1 = jump to the entry address, 0 = park. @{ */
#define BOOTSTS_BASE       0x40024000u
#define BOOTSTS_FLAG_OFF   0u
#define BOOTSTS_ENTRY_OFF  4u
/** @} */

/** @name Peripheral base addresses
 *  Slots are 1 KB apart, but each peripheral decodes only its real
 *  registers: an unimplemented offset inside a slot raises #BusFault_IRQn
 *  rather than reading zero. The UART is the standing example: only DIV
 *  (+0x0) and DATA (+0x4) exist. @{ */
#define UART_BASE     (PERIPH_BASE + 0x00000000)
#define LED_BASE      (PERIPH_BASE + 0x00020000)   /**< LEDs: a GPIO block. */
#define SWITCH_BASE   (PERIPH_BASE + 0x00020400)
#define BUTTON_BASE   (PERIPH_BASE + 0x00020800)
#define SEG7_BASE     (PERIPH_BASE + 0x00020C00)   /**< 7-segment scanner. */
#define SPI_BASE      (PERIPH_BASE + 0x00021000)   /**< SPI master, Pmod JA. */
#define SPI1_BASE     (PERIPH_BASE + 0x00021400)   /**< SPI master #2, Pmod JB. */
#define JA_GPIO_BASE  (PERIPH_BASE + 0x00021800)   /**< Display DC/RST pins, Pmod JA: a GPIO block. */
#define I2C_BASE      (PERIPH_BASE + 0x00022000)   /**< I2C master, Pmod JB top row (JB7/JB8). */
#define SPIMEM_BASE   (PERIPH_BASE + 0x00023C00)   /**< Flash controller configuration. */
#define IPC_BASE      (PERIPH_BASE + 0x00030000)   /**< Inter-core block, 4 KB window. */
#define DMA_BASE      (PERIPH_BASE + 0x00040000)   /**< DMA engine, 256 B window. */
#define BUSFAULT_BASE 0xE000ED00                   /**< Bus-fault recorder. */
/** @} */

/* The IPC registers the startup assembly itself touches (the boot ROM's
 * core 1 stub, fw/boot/trampoline.S), as plain offsets for the same reason
 * as the bases above: GNU as has no C struct. IPC_TypeDef below has the whole
 * map, with static asserts tying these to it. */
#define IPC_CORE1_ENTRY_OFF  0x400
#define IPC_CORE1_RUN_OFF    0x404
#define IPC_C1_STATUS_OFF    0x408

#ifndef __ASSEMBLER__

#include <stdint.h>
#include <stddef.h>

/** System clock in Hz. */
#ifndef SYS_CLK_HZ
#define SYS_CLK_HZ    50000000u
#endif

/**
 * @brief Interrupt numbers, which are also bit positions in the interrupt
 *        mask and pending words.
 *
 * 0..2 are core-internal, 3..31 are external lines. Lines 3, 4 and 5 are the
 * switch/button blocks and the bus-fault recorder; 6, 7 and 8 are the IPC
 * block (FIFO, doorbell) and the DMA engine; 9..31 are not wired. Enable a
 * line with IRQ_EnableIRQ() (core_picorv32.h) and handle it by defining the
 * matching handler (irq.h).
 */
typedef enum {
    Timer_IRQn    = 0,  /**< Built-in one-shot timer. */
    Ebreak_IRQn   = 1,  /**< EBREAK or illegal instruction. */
    /** The core itself refused an access (a misaligned load or store).
     *  Not the same as #BusFault_IRQn: this address never reached the bus. */
    BusError_IRQn = 2,
    Switch_IRQn   = 3,  /**< SWITCH block: any pending edge. */
    Button_IRQn   = 4,  /**< BUTTON block: any pending edge. */
    /** An access reached the bus but matched no peripheral, e.g. a load, store
     *  or call through a NULL or wild pointer. Not the same as #BusError_IRQn. */
    BusFault_IRQn = 5,
    IRQ6_IRQn     = 6,  /**< IPC: this core's receive FIFO is not empty. */
    IRQ7_IRQn     = 7,  /**< IPC: doorbell. */
    IRQ8_IRQn     = 8,  /**< DMA: a channel finished. */
    IRQ9_IRQn     = 9,  /**< 9..31 are not wired. */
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

/* ---- register layouts ------------------------------------------------------ */

/** Flash controller configuration. See the SPIMEM_CFG_* bits below. */
typedef struct {
    volatile uint32_t CFG;      /**< +0x0 Quad / DDR / dummy-cycle enable and bit-bang control. */
} SPIMEM_TypeDef;

/* +0x8 (STATUS) is reserved but intentionally not part of this struct: it is
 * not decoded in rtl/soc/soc.v, so a read or write there raises BusFault_IRQn
 * (IRQ 5) rather than silently returning zero. Add it here only once soc.v
 * actually decodes it. */
/** UART registers. Driver: uart.h. */
typedef struct {
    volatile uint32_t DIV;      /**< +0x0 Clock divider: baud rate = `SYS_CLK_HZ / (DIV + 2)`. */
    volatile uint32_t DATA;     /**< +0x4 Write: transmit one byte. Read: receive one byte, all ones if none. */
} UART_TypeDef;

/**
 * @brief General-purpose I/O block: every plain pin on the board is one of these.
 *
 * `LED_BASE` (16 pins), `SWITCH_BASE` (16), `BUTTON_BASE` (4) and `JA_GPIO_BASE`
 * (2, the display's DC/RST) share this layout; they differ in which pins can
 * drive (an LED or a display pin is output-only, a switch input-only) and in
 * whether the input is debounced (switches and buttons are). The block itself
 * allows any pin to be either, per `DIR`. Each pin has a direction (DIR),
 * an output latch (OUT), a sampled input (IN) and an optional edge interrupt.
 *
 * OUT_SET / OUT_CLR / OUT_XOR and DIR_SET / DIR_CLR change only the bits you
 * write, in one bus write, so a bit can be changed without the read-modify-
 * write of `OUT |= v`, which loses a bit if the other core changes a different
 * one of the same block in between. Reading any alias returns the register it
 * acts on. A DIR bit can only be set for a pin that can drive; the others read
 * 0. The interrupt line (level) is high while any IRQ_PEND bit is set, so a
 * handler must clear the bits it services. Driver: gpio.h.
 */
typedef struct {
    volatile uint32_t OUT;      /**< +0x00 RW   Output latch; a write replaces it. */
    volatile uint32_t OUT_SET;  /**< +0x04 WO   `OUT |= value`. */
    volatile uint32_t OUT_CLR;  /**< +0x08 WO   `OUT &= ~value`. */
    volatile uint32_t OUT_XOR;  /**< +0x0C WO   `OUT ^= value`. */
    volatile uint32_t IN;       /**< +0x10 RO   Pin levels, synchronised (and debounced where the block debounces). */
    volatile uint32_t DIR;      /**< +0x14 RW   1 = output. */
    volatile uint32_t DIR_SET;  /**< +0x18 WO   `DIR |= value`. */
    volatile uint32_t DIR_CLR;  /**< +0x1C WO   `DIR &= ~value`. */
    volatile uint32_t IRQ_RISE; /**< +0x20 RW   1 = a rising edge on this pin sets its IRQ_PEND bit. */
    volatile uint32_t IRQ_FALL; /**< +0x24 RW   1 = a falling edge on this pin sets its IRQ_PEND bit. */
    volatile uint32_t IRQ_PEND; /**< +0x28 RW1C Sticky edge flags. */
} GPIO_TypeDef;

/**
 * @brief 4-digit multiplexed 7-segment scanner. Driver: seg7.h; the font is
 *        in fw/devices/seg7/.
 *
 * The scan and the multiplexing run in hardware, the segment patterns come
 * from software: the register holds one raw byte per digit. After reset all
 * digits are dark.
 */
typedef struct {
    volatile uint32_t DATA;     /**< +0x0 RW Byte n = digit n (digit 0 = rightmost): bits 6:0 = segments A..G, bit 7 = decimal point, 1 = lit. */
} SEG7_TypeDef;

/**
 * @brief SPI master. Driver: spi.h.
 *
 * `SPI_BASE` (Pmod JA, bundled with the display GPIO as `JA`) and `SPI1_BASE`
 * (Pmod JB, the SD card) are two independent instances with this layout. Only
 * CPOL, CPHA and chip select are here (#SPI_CTRL_CPOL ...); a display's DC/RST
 * pins are plain GPIO (#DISP_GPIO_DC). A DATA write stalls the bus for the
 * whole 8-bit transfer. TXW, RXN and RXW are the FIFO/burst path for long
 * runs. Unrelated to #SPIMEM_TypeDef, which is wired to the boot flash.
 */
typedef struct {
    volatile uint32_t DIV;      /**< +0x0  RW SCK = `SYS_CLK_HZ / (2 * (DIV + 1))`. */
    volatile uint32_t CTRL;     /**< +0x4  RW #SPI_CTRL_CPOL, #SPI_CTRL_CPHA, #SPI_CTRL_CS. */
    volatile uint32_t DATA;     /**< +0x8  RW Write: transfer a byte (blocks). Read: pop one off the RX FIFO, else the last byte shifted in. */
    volatile uint32_t STAT;     /**< +0xC  RO #SPI_STAT_BUSY and the FIFO counts. */
    volatile uint32_t TXW;      /**< +0x10 W  Queue 4 bytes, bits 7:0 first; the store stalls until queued. */
    volatile uint32_t RXN;      /**< +0x14 W  Clock N more bytes in (MOSI held 0xFF); clears the RX FIFO first. */
    volatile uint32_t RXW;      /**< +0x18 R  Pop 4 bytes, first in bits 7:0; the load stalls until 4 are queued. */
} SPI_TypeDef;

/**
 * @brief I2C master on Pmod JB's top row. Driver: i2c.h.
 *
 * A CTRL write (START/STOP) and a DATA access both block the bus until the
 * I2C-bus action they request is complete.
 */
typedef struct {
    volatile uint32_t DIV;      /**< +0x0 RW Clock divider; see i2c_init(). */
    volatile uint32_t CTRL;     /**< +0x4 RW #I2C_CTRL_START, #I2C_CTRL_STOP, #I2C_CTRL_NACK, #I2C_CTRL_RXACK. */
    volatile uint32_t DATA;     /**< +0x8 RW Write: transmit a byte (blocks). Read: receive a byte (blocks). */
} I2C_TypeDef;

/**
 * @brief Inter-core block, reached by both cores. Driver: ipc.h.
 *
 * The map is sparse and grouped by function; the gaps are explicit padding,
 * and static asserts pin every offset to the hardware's. A read of an offset
 * that is no register, or a write by the wrong core to a core-0-only register,
 * is acknowledged like an unmapped access (read 0, write dropped) and
 * recorded in the requesting core's BUSFAULT.
 */
typedef struct {
    volatile uint32_t CORE_ID;       /**< +0x000 RO   0 or 1: the core reading it. */
    uint32_t          _r0[63];
    volatile uint32_t LOCK[16];      /**< +0x100 R/W  Read: 1 = acquired by this read, 0 = held. Write: release. */
    volatile uint32_t LOCK_STATUS;   /**< +0x140 RO   Bit n = lock n held. */
    volatile uint32_t LOCK_OWNER;    /**< +0x144 RO   Bit n = owner of lock n (0 while free). */
    volatile uint32_t LOCK_ERR;      /**< +0x148 RW1C Bit n = lock n released by a core that did not hold it. */
    uint32_t          _r1[45];
    volatile uint32_t FIFO_ST;       /**< +0x200 RO/W1C #IPC_FIFO_RX_VLD ... bits. */
    volatile uint32_t FIFO_WR;       /**< +0x204 WO   Push to the OTHER core's RX FIFO. */
    volatile uint32_t FIFO_RD;       /**< +0x208 RO   Pop from MY RX FIFO. */
    volatile uint32_t FIFO_IE;       /**< +0x20C RW   Bit 0: IRQ 6 (RX FIFO not empty) enable. */
    uint32_t          _r2[60];
    volatile uint32_t DB_SET;        /**< +0x300 WO   OR the mask into the OTHER core's DB_PEND. */
    volatile uint32_t DB_PEND;       /**< +0x304 RO/W1C My pending doorbell bits. */
    volatile uint32_t DB_IE;         /**< +0x308 RW   Doorbell interrupt mask: IRQ 7 = `\|(DB_PEND & DB_IE)`. */
    uint32_t          _r3[61];
    volatile uint32_t CORE1_ENTRY;   /**< +0x400 RW   Core 0 only: where core 1 jumps after its stub. */
    volatile uint32_t CORE1_RUN;     /**< +0x404 RW   Core 0 only: #IPC_RUN, #IPC_RUN_STOPPING. */
    volatile uint32_t C1_STATUS;     /**< +0x408 RW   Core 1 writes only: #IPC_C1_STARTED; reads 0 while core 1 is held. */
    uint32_t          _r4[61];
    volatile uint32_t IRQ_ROUTE;     /**< +0x500 RW   Core 0 only, frozen by ACCESS_LOCK: bits 1:0 switch (IRQ 3), 3:2 button (IRQ 4), each {core 1, core 0}. */
    uint32_t          _r5[63];
    volatile uint32_t ACCESS[10];    /**< +0x600 RW   Core 0 only, frozen by ACCESS_LOCK: bits 1:0 {core 1, core 0} may use peripheral d (`DEV_*` in ipc.h). */
    uint32_t          _r6[22];
    volatile uint32_t ACCESS_LOCK;   /**< +0x680 RW   Core 0 only: write 1, sticky until reset. */
} IPC_TypeDef;

_Static_assert(offsetof(GPIO_TypeDef, OUT_SET)  == 0x04, "GPIO OUT_SET offset");
_Static_assert(offsetof(GPIO_TypeDef, OUT_CLR)  == 0x08, "GPIO OUT_CLR offset");
_Static_assert(offsetof(GPIO_TypeDef, OUT_XOR)  == 0x0C, "GPIO OUT_XOR offset");
_Static_assert(offsetof(GPIO_TypeDef, IN)       == 0x10, "GPIO IN offset");
_Static_assert(offsetof(GPIO_TypeDef, DIR)      == 0x14, "GPIO DIR offset");
_Static_assert(offsetof(GPIO_TypeDef, DIR_SET)  == 0x18, "GPIO DIR_SET offset");
_Static_assert(offsetof(GPIO_TypeDef, DIR_CLR)  == 0x1C, "GPIO DIR_CLR offset");
_Static_assert(offsetof(GPIO_TypeDef, IRQ_RISE) == 0x20, "GPIO IRQ_RISE offset");
_Static_assert(offsetof(GPIO_TypeDef, IRQ_FALL) == 0x24, "GPIO IRQ_FALL offset");
_Static_assert(offsetof(GPIO_TypeDef, IRQ_PEND) == 0x28, "GPIO IRQ_PEND offset");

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

/**
 * @brief Bus-fault recorder: latches the first access that matched no
 *        peripheral.
 *
 * ADDR and INFO describe that first access only; see #BUSFAULT_PEND_OVFL for
 * what happens to a second one. The interrupt line is level-sensitive: a
 * handler must clear PEND before returning.
 */
typedef struct {
    volatile uint32_t ADDR;     /**< +0x0 RO   The faulting address. */
    volatile uint32_t INFO;     /**< +0x4 RO   #BUSFAULT_INFO_WRITE, #BUSFAULT_INFO_INSTR for that access. */
    volatile uint32_t PEND;     /**< +0x8 RW1C #BUSFAULT_PEND_FAULT, #BUSFAULT_PEND_OVFL. */
} BUSFAULT_TypeDef;

/**
 * @brief One DMA channel. Channel n is at offset `0x20 * n`.
 *
 * Configuration (SRC, DST, CNT and every CTRL field except START and ABORT) is
 * accepted only while the channel is idle. Driver: dma.h.
 */
typedef struct {
    volatile uint32_t SRC;      /**< +0x00 RW Source address, word aligned. */
    volatile uint32_t DST;      /**< +0x04 RW Destination address, word aligned. */
    volatile uint32_t CNT;      /**< +0x08 RW Words to move; reads the words still to go. */
    volatile uint32_t CTRL;     /**< +0x0C RW `DMA_CTRL_*` bits. */
    volatile uint32_t STATUS;   /**< +0x10 RO `DMA_STATUS_*` bits. */
    uint32_t          _pad[3];  /* channels are 0x20 apart */
} DMA_Channel_TypeDef;

/**
 * @brief DMA engine: four channels that move 32-bit words from SRC to DST,
 *        optionally paced by a peripheral's data request. Driver: dma.h.
 *
 * It reaches only the two SPI blocks' registers and the mailbox RAM
 * (#MBOX_BASE), never a core's private RAM or the flash, so a buffer it fills
 * or drains must be in `.shared` / `.shared_bss`. A channel acts for the core
 * that wrote START, with that core's peripheral ownership, and its finish
 * interrupt (#IRQ8_IRQn) goes to that core.
 */
typedef struct {
    DMA_Channel_TypeDef CH[4];   /**< Channels 0..3. */
    volatile uint32_t INTR;      /**< +0x80 RW1C Bit n: channel n finished with #DMA_CTRL_IRQ_EN set. */
    volatile uint32_t ACTIVE;    /**< +0x84 RO   Bit n: channel n is running. */
} DMA_TypeDef;

/** Number of DMA channels. */
#define DMA_NCHANNELS     4u

/** @name DMA channel CTRL bits @{ */
#define DMA_CTRL_START    (1u << 0)    /**< Write 1 to begin (reads 0). */
#define DMA_CTRL_SRC_INC  (1u << 1)    /**< SRC += 4 after each word. */
#define DMA_CTRL_DST_INC  (1u << 2)    /**< DST += 4 after each word. */
#define DMA_CTRL_TREQ(n)  ((uint32_t)(n) << 3)   /**< Pacing: one of the `DMA_TREQ_*` values. */
#define DMA_CTRL_IRQ_EN   (1u << 6)    /**< Raise #IRQ8_IRQn on the starting core when it finishes. */
#define DMA_CTRL_CHAIN_EN (1u << 7)    /**< On a clean finish, start channel DMA_CTRL_CHAIN_TO(). */
#define DMA_CTRL_CHAIN_TO(n) ((uint32_t)(n) << 8)   /**< Channel started by chaining. */
#define DMA_CTRL_ABORT    (1u << 11)   /**< Write 1 while running: stop at the next word boundary. */
/** @} */

/**
 * @name DMA_CTRL_TREQ values
 *  Which peripheral FIFO paces the channel. The SPI blocks raise "TX room"
 *  only when a whole TXW word fits and "RX ready" only when a whole RXW word
 *  is queued. While a channel uses a FIFO nothing else may. @{ */
#define DMA_TREQ_NONE     0u           /**< Never wait: memory to memory. */
#define DMA_TREQ_JA_TX    1u           /**< JA SPI TXW has room. */
#define DMA_TREQ_JA_RX    2u           /**< JA SPI RXW holds a word. */
#define DMA_TREQ_SPI1_TX  3u           /**< SPI1 TXW has room. */
#define DMA_TREQ_SPI1_RX  4u           /**< SPI1 RXW holds a word. */
/** @} */

/** @name DMA channel STATUS bits
 *  DONE and ERR stay set until the channel is started again. @{ */
#define DMA_STATUS_BUSY   (1u << 0)    /**< The channel is moving words. */
#define DMA_STATUS_DONE   (1u << 1)    /**< Every word was moved. */
#define DMA_STATUS_ERR    (1u << 2)    /**< An access was refused (not the core's to make), or the channel was aborted. */
#define DMA_STATUS_OWNER  (1u << 8)    /**< 1 = started by core 1. */
/** @} */

_Static_assert(sizeof(DMA_Channel_TypeDef) == 0x20, "DMA channels are 0x20 apart (rtl/dma/dma.v)");
_Static_assert(offsetof(DMA_TypeDef, INTR)   == 0x80, "DMA INTR offset (rtl/dma/dma.v)");
_Static_assert(offsetof(DMA_TypeDef, ACTIVE) == 0x84, "DMA ACTIVE offset (rtl/dma/dma.v)");
_Static_assert(offsetof(SPI_TypeDef, TXW) == 0x10 && offsetof(SPI_TypeDef, RXW) == 0x18,
               "SPI TXW/RXW offsets: the DMA addresses them directly (rtl/soc/soc.v)");

/** @name FIFO register addresses for DMA
 *  The addresses a channel is pointed at to move data through an SPI block's
 *  FIFO: TXW to send, RXW to receive. They are fixed addresses, so such a
 *  channel does not set the matching DMA_CTRL_*_INC. @{ */
#define SPI_TXW_ADDR      (SPI_BASE  + offsetof(SPI_TypeDef, TXW))
#define SPI_RXW_ADDR      (SPI_BASE  + offsetof(SPI_TypeDef, RXW))
#define SPI1_TXW_ADDR     (SPI1_BASE + offsetof(SPI_TypeDef, TXW))
#define SPI1_RXW_ADDR     (SPI1_BASE + offsetof(SPI_TypeDef, RXW))
/** @} */

/** @name Peripheral instances @{ */
#define SPIMEM        ((SPIMEM_TypeDef *)SPIMEM_BASE)
#define UART          ((UART_TypeDef *)UART_BASE)
#define LED           ((GPIO_TypeDef *)LED_BASE)         /**< LD0..LD15. */
#define SWITCH        ((GPIO_TypeDef *)SWITCH_BASE)      /**< The 16 slide switches. */
#define BUTTON        ((GPIO_TypeDef *)BUTTON_BASE)      /**< btnU/L/R/D, see #BTN_U. */
#define SEG7          ((SEG7_TypeDef *)SEG7_BASE)
#define SPI1          ((SPI_TypeDef *)SPI1_BASE)         /**< SPI master on Pmod JB. */
#define I2C           ((I2C_TypeDef *)I2C_BASE)
#define BUSFAULT      ((BUSFAULT_TypeDef *)BUSFAULT_BASE)
#define IPC           ((IPC_TypeDef *)IPC_BASE)
#define DMA           ((DMA_TypeDef *)DMA_BASE)
/** @} */

/**
 * @brief Pmod JA as one handle: the SPI master and the display's GPIO pins.
 *
 * Pmod JA carries one display, so its two hardware blocks (`SPI_BASE`,
 * `JA_GPIO_BASE`) are bundled here instead of being threaded through software
 * as two unrelated peripherals.
 */
typedef struct {
    SPI_TypeDef  *const spi;    /**< SPI master: CPOL/CPHA/CS and data. */
    GPIO_TypeDef *const gpio;   /**< Display DC/RST pins; see #DISP_GPIO_DC. */
} JA_TypeDef;

/**
 * @brief The Pmod JA handle: `JA.spi` and `JA.gpio`.
 *
 * A compound literal, not a stored object, so it costs nothing in a file that
 * does not use it. It is not a constant expression, so it cannot initialise a
 * file-scope `static const`.
 */
#define JA ((JA_TypeDef){ (SPI_TypeDef *)SPI_BASE, (GPIO_TypeDef *)JA_GPIO_BASE })

/**
 * @name SPIMEM->CFG bits
 *  Bit 31 picks the mode: 1 = the controller drives the flash itself (normal,
 *  memory-mapped execute in place through the flash window); 0 = bit-bang,
 *  where software drives chip select, clock and data directly and the register
 *  reads back the live data pins in bits 3:0. The hardware bootloader is the
 *  only user of bit-bang mode. Every write to CFG resets the controller;
 *  harmless in bit-bang mode. @{ */
#define SPIMEM_CFG_EN   (1u << 31)  /**< 1 = memory-mapped mode, 0 = bit-bang. */
#define SPIMEM_CFG_OE0  (1u << 8)   /**< Drive IO0 (MOSI) as an output. */
#define SPIMEM_CFG_CSB  (1u << 5)   /**< Chip select, active low: 0 = selected. */
#define SPIMEM_CFG_CLK  (1u << 4)   /**< SPI clock; idles low in mode 0. */
#define SPIMEM_CFG_DO0  (1u << 0)   /**< MOSI data bit, valid while OE0 is set. */
#define SPIMEM_CFG_DI1  (1u << 1)   /**< MISO: bit 1 of the live data-pin readback. */
/** @} */

/**
 * CPU address of the app image's Reset_Handler (the `.boot` section, inside
 * the flash window). The hardware bootloader releases the core here after a
 * successful 'G' or a window timeout with a programmed app. It is not the
 * CPU's reset vector: that is #BOOTROM_BASE. Keep it in sync by hand with the
 * app's own Reset_Handler address; nothing checks it.
 */
#define APP_ENTRY_ADDR  (FLASH_BASE + 0x1000)

/** @name BUTTON bit assignment @{ */
#define BTN_U         (1u << 0)     /**< Up. */
#define BTN_L         (1u << 1)     /**< Left. */
#define BTN_R         (1u << 2)     /**< Right. */
#define BTN_D         (1u << 3)     /**< Down. */
/** @} */

/** @name SPI->CTRL bits
 *  CPOL and CPHA pick the standard SPI mode 0..3. CS is a plain
 *  software-managed bit: 1 asserts chip select (drives the Pmod pin low), 0
 *  deasserts it. Bits above 2 read 0. @{ */
#define SPI_CTRL_CPOL (1u << 0)     /**< Clock polarity. */
#define SPI_CTRL_CPHA (1u << 1)     /**< Clock phase. */
#define SPI_CTRL_CS   (1u << 2)     /**< Chip select asserted. */
/** @} */

/** @name SPI->STAT bits and fields
 *  BUSY covers everything that could still put a byte on the wire: the engine
 *  mid-shift, a TXW word still queued, an RXN count outstanding. Test it
 *  before dropping chip select (a deselect with bytes still queued truncates
 *  the transfer) and before switching a window back to the byte path. The
 *  counts are bytes, not words. @{ */
#define SPI_STAT_BUSY        (1u << 0)        /**< Something may still go on the wire. */
#define SPI_STAT_TXCNT_MASK  (0x3Fu << 7)     /**< Bytes queued in the TX FIFO. */
#define SPI_STAT_RXCNT_MASK  (0x3Fu << 16)    /**< Bytes queued in the RX FIFO. */
/** @} */

/** @name I2C->CTRL bits
 *  START and STOP are self-clearing pulses: write 1 to issue the condition;
 *  the write blocks until it is on the bus, and they always read 0. NACK is a
 *  plain level: set it ahead of the last DATA read of a multi-byte read so
 *  that read answers with NACK instead of ACK. RXACK is read-only and latched
 *  after every DATA write completes. Bits above 3 read 0. @{ */
#define I2C_CTRL_START (1u << 0)    /**< Issue a (repeated) START. */
#define I2C_CTRL_STOP  (1u << 1)    /**< Issue a STOP. */
#define I2C_CTRL_NACK  (1u << 2)    /**< Answer the next received byte with NACK. */
#define I2C_CTRL_RXACK (1u << 3)    /**< The slave's answer to the last written byte: 0 = ACK, 1 = NACK. */
/** @} */

/** @name JA_GPIO->OUT bits
 *  Plain GPIO for an attached display's control pins (for example the
 *  ST7789), on Pmod JA's top row. Direct levels, no inversion, unrelated to
 *  SPI's CPOL/CPHA/CS. Bits above 1 read 0. @{ */
#define DISP_GPIO_DC  (1u << 0)     /**< Data/command select. */
#define DISP_GPIO_RST (1u << 1)     /**< Display reset. */
/** @} */

/** @name Edge modes for gpio_port_irq_config() (bit 0 = rising, bit 1 = falling) @{ */
#define GPIO_EDGE_NONE      0u      /**< No edge raises an interrupt. */
#define GPIO_EDGE_RISING    1u      /**< Rising edge. */
#define GPIO_EDGE_FALLING   2u      /**< Falling edge. */
#define GPIO_EDGE_BOTH      3u      /**< Either edge. */
/** @} */

/** @name IPC->FIFO_ST bits
 *  All describe "mine": this core's RX FIFO, or the other core's RX FIFO for
 *  TX_RDY. TX_OVF and RX_UDF are sticky; write 1 to clear. @{ */
#define IPC_FIFO_RX_VLD   (1u << 0)    /**< My RX FIFO holds data. */
#define IPC_FIFO_TX_RDY   (1u << 1)    /**< The other core's RX FIFO is not full. */
#define IPC_FIFO_TX_OVF   (1u << 2)    /**< Pushed while full (word dropped). */
#define IPC_FIFO_RX_UDF   (1u << 3)    /**< Popped while empty (read 0). */
#define IPC_FIFO_RX_LVL(st) (((st) >> 8) & 0x3Fu)   /**< Words in my RX FIFO, 0..32. */
/** @} */

/** @name IPC->CORE1_RUN bits
 *  Bit 0 is written, bit 1 is read-only. A stop request (writing 0 while
 *  core 1 runs) takes effect only once core 1 has no peripheral access in
 *  flight; until then bit 1 reads 1 and bit 0 reads 0. @{ */
#define IPC_RUN           (1u << 0)    /**< 1 = core 1 released. */
#define IPC_RUN_STOPPING  (1u << 1)    /**< A stop is pending: core 1 is finishing an access. */
/** @} */

/** IPC->C1_STATUS bit, written by core 1's boot-ROM stub: core 1 has started. */
#define IPC_C1_STARTED    (1u << 0)

/** @name BUSFAULT->INFO bits: which kind of access faulted @{ */
#define BUSFAULT_INFO_WRITE (1u << 0)  /**< The access was a write. */
#define BUSFAULT_INFO_INSTR (1u << 1)  /**< The access was an instruction fetch. */
/** @} */

/** @name BUSFAULT->PEND bits (write 1 to clear) @{ */
#define BUSFAULT_PEND_FAULT (1u << 0)  /**< A fault is recorded; ADDR and INFO are valid. */
#define BUSFAULT_PEND_OVFL  (1u << 1)  /**< Another fault arrived while FAULT was set; ADDR and INFO were not updated for it. */
/** @} */

#endif /* !__ASSEMBLER__ */

#include "picorv32/core_picorv32.h"

#ifndef __ASSEMBLER__
#include "picorv_soc/irq.h"
#include "picorv_soc/system.h"
#endif

#endif /* PICORV_SOC_H */
