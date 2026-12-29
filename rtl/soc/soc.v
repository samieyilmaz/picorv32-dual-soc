/* PicoRV32 SoC: CPU tiles + address decode + BRAM + QSPI flash reader
 * (cached, execute-in-place) + GPIO + UART.
 *
 * This file is the uncore: the boot ROM, every peripheral, the IPC block
 * (rtl/soc/ipc.v), the QSPI flash controller (spimemio, SPICFG), the miss
 * arbiter in front of it and the decode/arbitration/read mux for those
 * shared slaves. A CPU and everything private to it -- main BRAM, heap BRAM,
 * the flash cache, BUSFAULT -- is one CPU tile (rtl/soc/tile.v), instantiated
 * below twice: tile0 runs everything after reset, tile1 is held in reset
 * until core 0 sets the IPC block's CORE1_RUN (see "CPU tiles"). A tile
 * decodes its own regions and forwards every other address here on a
 * picorv32-style valid/ready bus (tN_ext_*); every shared slave has its own
 * 2:1 arbiter (rtl/bus/arb2.v) between the two tiles' ports (see "shared-slave
 * arbiters"). A tile's cache misses come here on a second port (fcN_sp_*),
 * through rtl/bus/arb_flash.v to spimemio.
 *
 * Memory map (CPU addresses):
 *
 *   0x00000000-0x07FFFFFF  unmapped          NULL guard band -- nothing is decoded
 *                                            below the flash window, so a null-pointer
 *                                            access falls into unmapped_sel instead of
 *                                            corrupting memory
 *   0x08000000-0x081FFFFF  flash window, RO  -> physical flash 0x200000-0x3FFFFF;
 *                                            .text/.rodata execute in place
 *   0x08001000             app entry         .boot -- where the bootloader jumps
 *   0x1FFF0000-0x1FFF1FFF  8 KB boot ROM, RO writes dropped but acked; dual-port, one
 *                                            port per tile, no arbiter (rtl/soc/bootrom.v).
 *                                            Core 0's PROGADDR_RESET = 0x1FFF0000, runs
 *                                            first on every reset: the UART ISP
 *                                            bootloader. Core 1's PROGADDR_RESET =
 *                                            0x1FFF1F00, the last 256 bytes: its
 *                                            start-up stub (fw/boot/trampoline.S)
 *   0x20000000-0x20000FFF  4 KB BRAM header  .isr_vector (32 words) + .itcm dispatcher,
 *                                            copied from flash at boot;
 *                                            PROGADDR_IRQ = 0x20000080
 *   0x20001000-0x20007FFF  28 KB BRAM        .data/.bss/stack (32 KB BRAM per tile,
 *                                            CORE0_BRAM_BITS below)
 *   0x30000000-0x30007FFF  32 KB HEAP BRAM   dedicated second rtl/mem/bram.v instance, heap only
 *                                            (per tile, CORE0_HEAP_BITS below)
 *                                            -- never holds code/.data/.bss/stack, so a
 *                                            runaway heap cannot corrupt them
 *   0x40000000             UART clock divider
 *   0x40000004             UART data
 *   0x40000008             reserved (STATUS) -- deliberately NOT decoded, see below
 *   0x40020000             LED gpio          bits [15:0] -> LD0..LD15; OUT/OUT_SET/OUT_CLR/
 *                                            OUT_XOR at +0x0..+0xC, IN, DIR, IRQ_* above
 *                                            (rtl/gpio/gpio.v, every GPIO block has this layout)
 *   0x40020400             SWITCH gpio       16 slide switches, input-only, debounced, IRQ 3
 *   0x40020800             BUTTON gpio       btnU/L/R/D, input-only, debounced, IRQ 4
 *   0x40020C00             SEG7 scanner      4-digit 7-segment, one raw segment
 *                                            byte per digit, hardware scan
 *                                            (rtl/seg7/seg7.v)
 *   0x40021000             SPI master        DIV/CTRL/DATA/STATUS/TXW/RXN/RXW,
 *                                            Pmod JA (rtl/spi/spi_master.v)
 *   0x40021400             SPI1 master       same registers, Pmod JB, second
 *                                            instance of the same
 *                                            rtl/spi/spi_master.v block
 *   0x40021800             JA_GPIO           display DC/RST GPIO, Pmod JA (rtl/gpio/gpio.v)
 *   0x40022000             I2C master        DIV/CTRL/DATA, Pmod JB top row (JB7/JB8),
 *                                            rtl/i2c/i2c_master.v
 *   0x40023C00             spimemio config   quad/DDR/dummy-cycle enable -- ours IS the
 *                                            flash controller's config register
 *   0x40030000-0x40030FFF  IPC block         CORE_ID, hardware locks, FIFOs, doorbell,
 *                                            core 1 run control, IRQ 6/7 (rtl/soc/ipc.v);
 *                                            undecoded offsets fault inside the block
 *   0x40040000-0x400400FF  DMA               four channels, SRC/DST/CNT/CTRL/STATUS each,
 *                                            INTR/ACTIVE; open to both cores (rtl/dma/dma.v)
 *   0x60000000-0x60001FFF  8 KB mailbox RAM  shared by both cores and reachable by the
 *                                            DMA (rtl/mem/bram.v behind its own rtl/bus/arb3.v):
 *                                            the firmware's .shared and .shared_bss
 *                                            sections
 *   0xE000ED00             BUSFAULT          first unmapped bus access, IRQ 5
 *                                            (rtl/soc/busfault.v)
 *
 * The address decode below (in_region() plus the BASE/BITS localparams under
 * "address decode"), together with the tile's own table in rtl/soc/tile.v for
 * the flash window, both BRAMs and BUSFAULT, is the authoritative,
 * synthesised version of this table -- if the two ever disagree, the
 * localparams win. The firmware side of that
 * agreement (fw/sdk/picorv_soc/picorv_soc.h) is a hand-copy of these
 * values and must be kept in sync by hand; there is no mechanical check for
 * it any more.
 *
 * Peripheral bases are spaced 1 KB apart, but each peripheral still decodes
 * only its real registers (4 B for a single register, 16 B for a register
 * block) rather than a full 1 KB slot. An unimplemented offset inside a slot
 * therefore still falls through to unmapped_sel and is recorded by BUSFAULT
 * instead of quietly reading zero -- see UART_BASE below.
 *
 * The flash window is read through flash_cache, a read-only cache that sits
 * in front of spimemio -- .text/.rodata execute in place straight out of
 * flash forever, they are never copied into BRAM.
 *
 * Nothing at all is decoded below the flash window, so the bottom 128 MB is a
 * NULL guard band. The vector table used to live at address 0, which made a
 * null store silently overwrite it; now a null store is dropped by
 * unmapped_sel, a null read returns 0, and a call through a null function
 * pointer fetches 0x00000000 -- an illegal instruction, caught by
 * CATCH_ILLINSN below and reported as IRQ 1 (or as `trap` if IRQs are still
 * masked). BUSFAULT records all three.
 *
 * Every peripheral but BUSFAULT sits in one region under 0x40000000. The
 * previous map inherited picosoc's split across 0x0200_xxxx and 0x0300_xxxx,
 * which grouped nothing: UART shared spimemio's block (packed at +4/+8, with
 * no room to grow), while the LED and the switch/button blocks lived a whole region
 * away. UART now has its own base with room above it. BRAM, flash and the
 * boot ROM stay exact-size decodes (not picosoc's 16MB top-byte windows) so
 * an out-of-bounds access still falls into unmapped_sel instead of aliasing
 * back into real memory.
 *
 * The flash window is biased by +2MB so the payload sits above the FPGA
 * bitstream while the linker still sees the 0x08000000 origin. The bias
 * itself is the FLASH_PHYS_BASE parameter below; every other place that needs
 * to agree with it (the top-level Makefile's FLASH_OFFSET, the fw hex images,
 * this file's own FLASH_BASE localparam vs. the linker script's FLASH
 * origin) must be kept in sync by hand -- there is no mechanical check for
 * it any more.
 */

module soc #(
    parameter integer GPIO_SAMPLE_CYCLES = 500000, /* 10 ms at 50 MHz; see rtl/gpio/gpio.v */
    parameter         BOOTROM_INIT       = "",     /* rtl/soc/bootrom.v $readmemh image; with the
                                                    * hardware bootloader this is the trampoline
                                                    * image (fw/boot/trampoline.S) */
    /* The bootloader's sync window, in clocks (100 M = 2 s at 50 MHz).
     * A parameter so sim targets can shorten the dead wait when no host
     * ever syncs: sim/soc/tb_dual.v passes a few hundred cycles to start its
     * apps through the real boot path; everything real uses the default. */
    parameter [31:0]  BOOT_WINDOW_CYCLES = 32'd100_000_000,
    /* Physical flash offset the CPU's 2 MB flash window (FLASH_BASE below)
     * is biased to -- see the file header comment. Named here (rather than
     * left as the bare {3'b001, ...} concatenation this replaces) so the
     * value has one Verilog-side home; it must be kept in sync by hand
     * against the top-level Makefile's FLASH_OFFSET and the linker script
     * (no mechanical check for it any more). Left at its default everywhere real:
     * flow/vivado/build.tcl instantiates `top`/`soc` with no generics for this,
     * so it only ever gets the value below.
     */
    parameter [31:0]  FLASH_PHYS_BASE    = 32'h0020_0000
) (
    input         clk,
    input         resetn,

    /* Level that goes high when any tile traps (picorv32 parks there);
     * board/basys3/top.v ORs it onto the LEDs so a hang is visible. */
    output        trap,

    output [15:0] leds,

    output [ 7:0] seg_n,   /* 7-segment cathodes A..G,DP, active low (rtl/seg7/seg7.v) */
    output [ 3:0] an_n,    /* 7-segment digit anodes, active low, bit 0 = rightmost */

    input  [15:0] sw,     /* 16 slide switches, debounced through rtl/gpio/gpio.v */
    input  [ 3:0] btn,    /* bit 0=U, 1=L, 2=R, 3=D; btnC is the reset, not a GPIO input */

    output        ser_tx,
    input         ser_rx,

    /* SPI master (rtl/spi/spi_master.v), wired out to Pmod JA in board/basys3/top.v.
     * CPOL/CPHA/CS only -- DC/RST are separate GPIO below. */
    output        spi_sck,
    output        spi_mosi,
    input         spi_miso,
    output        spi_cs_n,

    /* SPI master #2 (rtl/spi/spi_master.v), a second independent instance
     * wired out to Pmod JB in board/basys3/top.v -- same register shape as SPI
     * above, just its own DIV/CTRL/DATA block and its own bus. */
    output        spi1_sck,
    output        spi1_mosi,
    input         spi1_miso,
    output        spi1_cs_n,

    /* GPIO (rtl/gpio/gpio.v), a 2-bit instance for Pmod JA's display: bit0 DC,
     * bit1 RST -- plain levels, no inversion, unrelated to the SPI protocol
     * above. Output-only pads. */
    output        ja_gpio_dc,
    output        ja_gpio_rst,

    /* I2C master (rtl/i2c/i2c_master.v), wired out to Pmod JB's top row
     * (JB7/JB8) in board/basys3/top.v -- unrelated to SPI1 above, which sits on
     * JB's bottom row (JB1-4) for the SD card. True open-drain: this
     * module only ever drives a line low or releases it, never drives
     * high, so it exposes a bare oe per line rather than SPI's push-pull
     * signals; i2c_sda_i is the only input (no clock-stretching support,
     * so SCL's own level is never read back). */
    output        i2c_scl_oe,
    output        i2c_sda_oe,
    input         i2c_sda_i,

    /* QSPI flash, split into the three-signal form the pads need: *_oe
     * drives the pad's tristate (board/basys3/top.v wires it to the IOBUF's
     * active-low .T, and *_do through the buffer that only matters when the
     * pad drives), *_do is the pad's output data, *_di its input data.
     * STARTUPE2 supplies CCLK (top.v), so flash_clk is the data input. */
    output        flash_csb,
    output        flash_clk,
    output        flash_io0_oe, flash_io1_oe, flash_io2_oe, flash_io3_oe,
    output        flash_io0_do, flash_io1_do, flash_io2_do, flash_io3_do,
    input         flash_io0_di, flash_io1_di, flash_io2_di, flash_io3_di
);

    /* ---------------- address map ---------------- */

    /* One region compare for the whole map: true when `addr` lies inside the
     * naturally-aligned region of 2**bits bytes starting at `base`. Both base
     * and bits are elaboration-time constants, so this folds to the same
     * handful of address-bit comparisons the hand-written slices were. */
    function automatic in_region;
        input [31:0] addr;
        input [31:0] base;
        input integer bits;
        begin
            in_region = (addr >> bits) == (base >> bits);
        end
    endfunction

    /* Base/size for every decoded region -- see the memory map in the file
     * header comment above, which this table must stay in sync with. Sizes
     * are given as log2(bytes): BITS = 2 means a 4-byte (one word) region.
     *
     * Every base is a plain literal rather than a "GROUP + offset"
     * expression: there is no bus group here to name honestly -- the
     * grouping is a familiar address spacing, noted in the comments, not a
     * hierarchy (see the file header). picorv_soc.h's copy of these values
     * must be kept in sync by hand.
     *
     * SPICFG, LED and each of UART's two decoded registers are single 32-bit
     * registers, so BITS = 2 makes in_region() compare addr[31:2] rather than
     * the exact-match on the full address the hand-written decode used.
     * picorv32 has CATCH_MISALIGN enabled, so it never presents a misaligned
     * address on this bus -- every access here is naturally word-aligned
     * already, and the two forms select exactly the same addresses.
     *
     * Peripheral bases are 1 KB apart but decoded exact-size: an offset
     * inside a slot that no BITS window covers falls through to
     * unmapped_sel/BUSFAULT rather than reading zero. That is deliberate --
     * do not widen a peripheral's BITS to "round it up" to its slot. */

    /* Memory regions. The boot ROM is rtl/soc/bootrom.v. The flash window, both
     * BRAMs and BUSFAULT are decoded inside the tile (rtl/soc/tile.v) and never
     * reach this table; FLASH_BITS is repeated here only for the
     * FLASH_PHYS_BASE guard and the width of the caches' miss ports and the
     * miss arbiter, and must match the tile's. */
    localparam integer FLASH_BITS = 21;                                                     /*  2 MB  */
    localparam [31:0] BOOTROM_BASE  = 32'h1FFF_0000;  localparam integer BOOTROM_BITS  = 13;  /*  8 KB  */
    localparam [31:0] MBOX_BASE     = 32'h6000_0000;  localparam integer MBOX_BITS     = 13;  /*  8 KB  */

    /* Peripherals. UART is at the peripheral base; the LED and the two
     * input GPIO blocks follow 1 KB apart from 0x4002_0000; SPICFG tops the
     * group. Only DIV (UART_BASE+0x0) and DATA (UART_BASE+0x4)
     * are decoded below; +0x8 is reserved for a future STATUS register and is
     * deliberately left OUT of the decode, so an access there falls through
     * to unmapped_sel/BUSFAULT (IRQ 5) instead of silently reading zero --
     * do not "fix" that by adding a third sel. */
    localparam [31:0] UART_BASE     = 32'h4000_0000;  localparam integer UART_BITS     =  2;  /*  4 B   */
    localparam [31:0] LED_BASE      = 32'h4002_0000;  localparam integer LED_BITS      = 6;  /* 64 B   */
    localparam [31:0] SW_BASE       = 32'h4002_0400;  localparam integer SW_BITS       = 6;  /* 64 B   */
    localparam [31:0] BTN_BASE      = 32'h4002_0800;  localparam integer BTN_BITS      = 6;  /* 64 B   */
    localparam [31:0] SEG7_BASE     = 32'h4002_0C00;  localparam integer SEG7_BITS     = 2;  /*  4 B   */

    /* SPI master (rtl/spi/spi_master.v), Pmod JA. Individually decoded
     * registers, spaced like UART's DIV/DATA: +0xC is STATUS (the slot the
     * original three-register layout deliberately left undecoded), and
     * +0x10/+0x14/+0x18 are the FIFO/burst path (TXW/RXN/RXW) -- see the
     * register-map comment in rtl/spi/spi_master.v. */
    localparam [31:0] SPI_BASE      = 32'h4002_1000;
    localparam [31:0] SPI_DIV_BASE  = SPI_BASE + 32'h0;  localparam integer SPI_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI_CTRL_BASE = SPI_BASE + 32'h4;  localparam integer SPI_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI_DATA_BASE = SPI_BASE + 32'h8;  localparam integer SPI_DATA_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI_STAT_BASE = SPI_BASE + 32'hC;  localparam integer SPI_STAT_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI_TXW_BASE  = SPI_BASE + 32'h10; localparam integer SPI_TXW_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI_RXN_BASE  = SPI_BASE + 32'h14; localparam integer SPI_RXN_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI_RXW_BASE  = SPI_BASE + 32'h18; localparam integer SPI_RXW_BITS  = 2;  /*  4 B   */

    /* SPI master #2 (rtl/spi/spi_master.v), Pmod JB. One slot up from SPI
     * above, same register layout, SD card only. */
    localparam [31:0] SPI1_BASE      = 32'h4002_1400;
    localparam [31:0] SPI1_DIV_BASE  = SPI1_BASE + 32'h0;  localparam integer SPI1_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI1_CTRL_BASE = SPI1_BASE + 32'h4;  localparam integer SPI1_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI1_DATA_BASE = SPI1_BASE + 32'h8;  localparam integer SPI1_DATA_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI1_STAT_BASE = SPI1_BASE + 32'hC;  localparam integer SPI1_STAT_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI1_TXW_BASE  = SPI1_BASE + 32'h10; localparam integer SPI1_TXW_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI1_RXN_BASE  = SPI1_BASE + 32'h14; localparam integer SPI1_RXN_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI1_RXW_BASE  = SPI1_BASE + 32'h18; localparam integer SPI1_RXW_BITS  = 2;  /*  4 B   */

    /* GPIO (rtl/gpio/gpio.v), a display's DC/RST control pins on Pmod JA,
     * unrelated to the SPI protocol itself -- they are ordinary pins, not
     * part of SPI's CTRL register. */
    localparam [31:0] JA_GPIO_BASE  = 32'h4002_1800;  localparam integer JA_GPIO_BITS  = 6;  /* 64 B   */

    /* Every GPIO block decodes a 64 B window: the register map is the same
     * for all of them (see the file header of rtl/gpio/gpio.v). */

    /* I2C master (rtl/i2c/i2c_master.v), Pmod JB top row (JB7/JB8). Same
     * three-individually-decoded-register shape as SPI/SPI1 above, and
     * the same deliberately-undecoded +0xC -- see the register-map
     * comment in rtl/i2c/i2c_master.v. */
    localparam [31:0] I2C_BASE      = 32'h4002_2000;
    localparam [31:0] I2C_DIV_BASE  = I2C_BASE + 32'h0;  localparam integer I2C_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] I2C_CTRL_BASE = I2C_BASE + 32'h4;  localparam integer I2C_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] I2C_DATA_BASE = I2C_BASE + 32'h8;  localparam integer I2C_DATA_BITS = 2;  /*  4 B   */

    localparam [31:0] SPICFG_BASE   = 32'h4002_3C00;  localparam integer SPICFG_BITS   = 2;  /*  4 B   */

    /* BOOTSTS: the hardware bootloader's two-word decision register, in a
     * free 1 KB slot of the peripheral group (unmapped before the hardware
     * bootloader was added). The
     * trampoline reads it once, right after bootfsm releases the tile;
     * nothing else does. RO, always ready, written only by bootfsm. */
    localparam [31:0] BOOTSTS_BASE  = 32'h4002_4000;  localparam integer BOOTSTS_BITS  = 3;  /*  8 B   */

    /* IPC block (rtl/soc/ipc.v), one 4 KB window above the peripheral group.
     * Unlike the peripherals above, its window is decoded whole here and
     * the block itself refuses the offsets that are no register (its `err`,
     * which comes back as ext_unmapped -- see rtl/soc/ipc.v): its register map
     * is sparse and grouped by function, and repeating it in this table
     * would be a second copy to keep in sync. The outcome for software is
     * the same as for an undecoded peripheral offset: a BUSFAULT record. */
    localparam [31:0] IPC_BASE      = 32'h4003_0000;  localparam integer IPC_BITS      = 12;  /*  4 KB  */

    /* DMA engine's registers (rtl/dma/dma.v): 256 bytes, four channels at 0x20
     * apart plus INTR/ACTIVE at 0x80. Like the IPC block and the mailbox RAM it
     * is open to both cores (outside the ACCESS mask: ownership of the DMA is
     * per channel, by whichever core starts it), but unlike them the engine
     * itself is not allowed to reach it -- see dma_ok below. */
    localparam [31:0] DMA_BASE      = 32'h4004_0000;  localparam integer DMA_BITS      = 8;   /* 256 B  */

    /* Every peripheral sits in a 1 KB slot (bases 1 KB apart, above), so
     * once a slave's arbiter has picked a master, the slave needs only the
     * offset inside its slot: the slot itself was matched per tile before
     * arbitration (see "shared-slave arbiters"). */
    localparam integer PSLOT_BITS = 10;

    /* ---------------- CPU tiles ---------------- */

    /* Both cores boot from the boot ROM, an uncore slave, so their reset
     * addresses are named here next to BOOTROM_BASE and guarded against it
     * below; PROGADDR_IRQ and STACKADDR point into the tile's own BRAM and
     * are named and guarded in rtl/soc/tile.v. Core 0 resets into the
     * trampoline once bootfsm releases it, core 1 into its stub in the last
     * 256 bytes of the ROM; fw/boot/trampoline.ld pins both and asserts them. */
    localparam [31:0] PROGADDR_RESET_L  = 32'h1FFF_0000;
    localparam [31:0] PROGADDR_RESET_C1 = 32'h1FFF_1F00;

    /* Each tile's private memory sizes, log2(bytes), and the BRAM budget
     * they come from. The xc7a35t has 50 RAMB36, each 4 KB of 32-bit data;
     * every memory below is a power of two (exact-size decode), so it costs
     * size/4 KB blocks:
     *
     *   tile0: BRAM 32 KB (8) + heap 32 KB (8) + flash cache 8 KB (2)  = 18
     *   tile1: BRAM 32 KB (8) + heap 32 KB (8) + flash cache 8 KB (2)  = 18
     *   mailbox RAM 8 KB (one rtl/mem/bram.v behind its own arbiter)       =  2
     *                                                                   ----
     *                                                                    38 of 50
     *   (the 8 KB boot ROM, 2 blocks if it were inferred as block RAM, holds
     *   a ~40-word image now and synthesis keeps it in distributed logic)
     *
     * What the firmware actually needs (measured on every example's ELF):
     * at most ~11 KB of the BRAM (4 KB IRQ header + .data/.bss + the 1 KB
     * IRQ stack, slideshow being the largest, + well under 1 KB of main
     * stack), and at most ~1.2 KB of heap (the heap example: newlib-nano's
     * 1 KB stdout buffer plus its list nodes; no other example calls
     * malloc). The single core had 64 KB + 64 KB (36 blocks); two such tiles
     * would be 68 + 4 = 72 blocks, so something had to shrink. Step 1 of the
     * dual-core work cut the heap to 16 KB (the memory nothing used) and kept
     * the BRAM at 64 KB, 48 of 50 blocks. Now both are 32 KB: each is still
     * about three times the largest measured need (BRAM) or more than twenty
     * times it (heap), a runaway allocator still hits its own region's fault
     * and never .data/.bss/stack, and the eight blocks freed are headroom
     * (12 spare). STACKADDR moved to 0x20008000 with it.
     *
     * Both tiles get the same sizes on purpose, although the parameters
     * allow core0 to be larger: both cores run one firmware image linked
     * with one linker script (fw/sdk/picorv32/picorv_soc.ld), so
     * every .data/.bss/stack address that fits core0's BRAM must fit core1's
     * too, and the stack top the script derives must be the top of both.
     * Asymmetric sizes would need a second set of linker guards for core1
     * and a second stack top in its start-up; equal sizes need neither. The
     * two spare blocks are the margin.
     *
     * picorv_soc.ld's BRAM/HEAP regions and its ASSERTs must match core0's
     * values here, and picorv_soc.h's HEAP_SIZE too -- kept in sync by hand.
     * STACKADDR is derived from BRAM_BITS so it cannot drift from it; the
     * tile guards it anyway. */
    localparam integer CORE0_BRAM_BITS = 15;  /* 32 KB */
    localparam integer CORE0_HEAP_BITS = 15;  /* 32 KB */
    localparam integer CORE1_BRAM_BITS = 15;  /* 32 KB */
    localparam integer CORE1_HEAP_BITS = 15;  /* 32 KB */

    localparam [31:0] TILE_BRAM_BASE   = 32'h2000_0000;  /* rtl/soc/tile.v BRAM_BASE */
    localparam [31:0] CORE0_STACKADDR  = TILE_BRAM_BASE + (32'h1 << CORE0_BRAM_BITS);
    localparam [31:0] CORE1_STACKADDR  = TILE_BRAM_BASE + (32'h1 << CORE1_BRAM_BITS);

    /* The uncore side of each tile's ext_* port. tN_ext_valid is already
     * qualified by the tile: it is high only for an address the tile does
     * not own, so every hit below is a plain region match on it. */
    wire        t0_ext_valid,    t1_ext_valid;
    wire        t0_ext_ready,    t1_ext_ready;
    wire [31:0] t0_ext_addr,     t1_ext_addr;
    wire [31:0] t0_ext_wdata,    t1_ext_wdata;
    wire [ 3:0] t0_ext_wstrb,    t1_ext_wstrb;
    reg  [31:0] t0_ext_rdata,    t1_ext_rdata;
    wire        t0_ext_unmapped, t1_ext_unmapped;

    /* Each cache's miss port, toward the miss arbiter and spimemio below. */
    wire                  fc0_sp_valid,  fc1_sp_valid;
    wire                  fc0_sp_ready,  fc1_sp_ready;
    wire [FLASH_BITS-1:0] fc0_sp_addr,   fc1_sp_addr;
    wire [31:0]           fc_sp_rdata;   /* broadcast to both caches */

    /* IRQ lines into the tiles. Bit 5 (BUSFAULT) is each tile's own and
     * bits [2:0] are core-internal, so those stay zero here. Bits 6 and 7
     * are the IPC block's, one pair per core: IRQ 6 = my RX FIFO not empty
     * (gated by my FIFO_IE), IRQ 7 = |(my DB_PEND & DB_IE). Both are levels
     * that fall once software drains the FIFO or clears DB_PEND, like
     * SWITCH/BUTTON's |PEND, so they sit with them among the unlatched bits
     * of the tile's LATCHED_IRQ (rtl/soc/tile.v). Bit 3 is SWITCH's irq, bit 4
     * BUTTON's, and each goes to the tile(s) IRQ_ROUTE selects -- two bits
     * per source, {core 1, core 0}, so a source can go to either core, both
     * or neither. The routing is a plain AND per tile: the source is still
     * one level (|PEND), and with both cores selected each sees the same
     * level, so who clears PEND is software's business (an interrupt is
     * shared only by agreement; docs/dual-core-design.md, "Interrupts (per
     * core)"). The reset default routes both to core 0, as before there
     * were two cores. A route that changes while the source is pending just
     * changes who sees the level: software that cares sets it once, before
     * the lock (ipc_setup). Bits [31:8] are tied off, the hook for future
     * sources. */
    wire        sw_irq, btn_irq;
    wire [ 1:0] ipc_irq_fifo, ipc_irq_db;   /* bit N = core N */
    wire [ 1:0] dma_irq;                    /* bit N = core N: a finished channel it started */

    /* The SPI blocks' data requests for the DMA (rtl/dma/dma.v), declared here so
     * the engine's instance can take them before the blocks themselves appear. */
    wire        spi_dreq_tx_room,  spi_dreq_rx_ready;
    wire        spi1_dreq_tx_room, spi1_dreq_rx_ready;

    /* The IPC block's ownership registers (ACCESS is used in "Peripheral
     * ownership" below; IRQ_ROUTE here). Declared ahead of their users,
     * driven by ipc_i at the end of the file. */
    wire [ 3:0] ipc_irq_route;              /* {button core1, core0, switch core1, core0}, see ipc.v */
    wire [19:0] ipc_access;                 /* ACCESS[d] at [2d+1:2d] = {core 1, core 0} */
    wire        ipc_access_lock;

    wire [31:0] tile0_irq = {23'b0, dma_irq[0], ipc_irq_db[0], ipc_irq_fifo[0], 1'b0,
                             btn_irq && ipc_irq_route[2], sw_irq && ipc_irq_route[0], 3'b0};
    wire [31:0] tile1_irq = {23'b0, dma_irq[1], ipc_irq_db[1], ipc_irq_fifo[1], 1'b0,
                             btn_irq && ipc_irq_route[3], sw_irq && ipc_irq_route[1], 3'b0};

    /* Core 0's reset gate: the hardware bootloader holds both tiles until
     * its decision; the trampoline then runs from the ROM. */
    wire core0_resetn = resetn && boot_release;

    tile #(
        .PROGADDR_RESET (PROGADDR_RESET_L),
        .STACKADDR      (CORE0_STACKADDR),
        .BRAM_BITS      (CORE0_BRAM_BITS),
        .HEAP_BITS      (CORE0_HEAP_BITS)
    ) tile0 (
        .clk          (clk),
        .resetn       (core0_resetn),
        .trap         (trap),
        .ext_irq      (tile0_irq),

        .ext_valid    (t0_ext_valid),
        .ext_ready    (t0_ext_ready),
        .ext_addr     (t0_ext_addr),
        .ext_wdata    (t0_ext_wdata),
        .ext_wstrb    (t0_ext_wstrb),
        .ext_rdata    (t0_ext_rdata),
        .ext_unmapped (t0_ext_unmapped),

        .sp_valid     (fc0_sp_valid),
        .sp_ready     (fc0_sp_ready),
        .sp_addr      (fc0_sp_addr),
        .sp_rdata     (fc_sp_rdata)
    );

    /* Core 1's run control. Core 1 is held in reset until core 0 sets the
     * IPC block's CORE1_RUN (rtl/soc/ipc.v), which only core 0 may write; so
     * core1_resetn is resetn && CORE1_RUN -- ANDed with resetn rather than
     * used on its own, so that core 1 also stays in reset through every
     * system reset (CORE1_RUN resets to 0) until core 0 starts it again.
     * Released, core 1 starts at its own reset vector, the stub at the top of
     * the boot ROM, which reports `started` and jumps to CORE1_ENTRY.
     *
     * Putting core 1 back into reset while it is stalled in a peripheral
     * access -- a UART/SPI/I2C data write waiting for its byte -- would
     * abandon an access the peripheral has already latched: it would finish
     * the byte on its own, and a core 0 access to the same peripheral arriving
     * before then could be acknowledged when the orphaned transfer completes,
     * without its own byte having been sent (spi_master.v and i2c_master.v
     * start a transfer only from idle, and report done for whichever write is
     * waiting). So the stop is a handshake, not an instant: the IPC block
     * (rtl/soc/ipc.v, "Stopping core 1") asserts the reset only once
     * c1_idle says no shared arbiter is serving core 1 an unfinished
     * transaction, and while a stop is pending (core1_stopping) core 1 may
     * finish the transaction it has in flight but starts no new one. The
     * wait is bounded by that one transaction. Core 1's requests to the
     * shared slaves are also masked outright while it is in reset, since
     * picorv32's mem_valid is a register that can still be high in the first
     * cycle of its reset; such a request could otherwise start a transaction
     * that nothing will wait for. */
    wire core1_run;
    wire core1_stopping;
    /* boot_release: the hardware bootloader's gate on both tiles. */
    wire core1_resetn = resetn && core1_run && boot_release;

    /* tile1_trap is left unused: the board's trap output stays core0's.
     *
     * tile1 used to carry keep_hierarchy: while its reset was a constant 0
     * it was dead logic that a flattening synthesis deleted. With CORE1_RUN
     * a register core 0 can write, the tile is live logic and synthesis
     * keeps it on its own. */
    wire tile1_trap;

    tile #(
        .PROGADDR_RESET (PROGADDR_RESET_C1),
        .STACKADDR      (CORE1_STACKADDR),
        .BRAM_BITS      (CORE1_BRAM_BITS),
        .HEAP_BITS      (CORE1_HEAP_BITS)
    ) tile1 (
        .clk          (clk),
        .resetn       (core1_resetn),
        .trap         (tile1_trap),
        .ext_irq      (tile1_irq),

        .ext_valid    (t1_ext_valid),
        .ext_ready    (t1_ext_ready),
        .ext_addr     (t1_ext_addr),
        .ext_wdata    (t1_ext_wdata),
        .ext_wstrb    (t1_ext_wstrb),
        .ext_rdata    (t1_ext_rdata),
        .ext_unmapped (t1_ext_unmapped),

        .sp_valid     (fc1_sp_valid),
        .sp_ready     (fc1_sp_ready),
        .sp_addr      (fc1_sp_addr),
        .sp_rdata     (fc_sp_rdata)
    );

    /* ---------------- address decode ---------------- */

    /* One bit per arbitrated shared slave: each peripheral block, SPICFG,
     * the IPC block and the mailbox RAM. Each has its own rtl/bus/arb2.v below,
     * and the index is also its position in the s_* vectors between the
     * arbiters and the slaves. A peripheral with several registers is one
     * slave (its registers share one state machine, so they share one
     * arbiter). The boot ROM is not in this list: it is dual-ported, one port
     * per tile, and needs no arbiter (see "boot ROM"). */
    localparam integer S_UART    = 0,
                       S_LED     = 1,
                       S_SW      = 2,
                       S_BTN     = 3,
                       S_SEG7    = 4,
                       S_SPI     = 5,
                       S_SPI1    = 6,
                       S_JA_GPIO = 7,
                       S_I2C     = 8,
                       S_SPICFG  = 9,
                       S_IPC     = 10,
                       S_MBOX    = 11,
                       S_DMA     = 12,
                       S_BOOT    = 13,   /* BOOTSTS: read-only, written by bootfsm */
                       NS        = 14;

    /* Which shared slave an address hits, as a one-hot (or all-zero) vector.
     * One function for both tiles, so their decodes cannot differ. Each
     * slave's bit is the exact union of its registers, not its 1 KB slot:
     * UART_BASE + 0x8 (STATUS) and SPI/SPI1/I2C_BASE + 0xC (a future
     * STATUS/IRQ register) are intentionally not in any slave's bit -- see
     * the comments on UART_BASE and SPI_BASE above -- and fall through to
     * unmapped below. */
    function automatic [NS-1:0] slave_hit;
        input [31:0] a;
        begin
            slave_hit = {NS{1'b0}};
            slave_hit[S_UART]    = in_region(a, UART_BASE + 32'h0, UART_BITS) ||
                                   in_region(a, UART_BASE + 32'h4, UART_BITS);
            slave_hit[S_LED]     = in_region(a, LED_BASE,  LED_BITS);
            slave_hit[S_SW]      = in_region(a, SW_BASE,   SW_BITS);
            slave_hit[S_BTN]     = in_region(a, BTN_BASE,  BTN_BITS);
            slave_hit[S_SEG7]    = in_region(a, SEG7_BASE, SEG7_BITS);
            slave_hit[S_SPI]     = in_region(a, SPI_DIV_BASE,  SPI_DIV_BITS)  ||
                                   in_region(a, SPI_CTRL_BASE, SPI_CTRL_BITS) ||
                                   in_region(a, SPI_DATA_BASE, SPI_DATA_BITS)  ||
                                   in_region(a, SPI_STAT_BASE, SPI_STAT_BITS) ||
                                   in_region(a, SPI_TXW_BASE,  SPI_TXW_BITS)  ||
                                   in_region(a, SPI_RXN_BASE,  SPI_RXN_BITS)  ||
                                   in_region(a, SPI_RXW_BASE,  SPI_RXW_BITS);
            slave_hit[S_SPI1]    = in_region(a, SPI1_DIV_BASE,  SPI1_DIV_BITS)  ||
                                   in_region(a, SPI1_CTRL_BASE, SPI1_CTRL_BITS) ||
                                   in_region(a, SPI1_DATA_BASE, SPI1_DATA_BITS) ||
                                   in_region(a, SPI1_STAT_BASE, SPI1_STAT_BITS) ||
                                   in_region(a, SPI1_TXW_BASE,  SPI1_TXW_BITS)  ||
                                   in_region(a, SPI1_RXN_BASE,  SPI1_RXN_BITS)  ||
                                   in_region(a, SPI1_RXW_BASE,  SPI1_RXW_BITS);
            slave_hit[S_JA_GPIO] = in_region(a, JA_GPIO_BASE, JA_GPIO_BITS);
            slave_hit[S_I2C]     = in_region(a, I2C_DIV_BASE,  I2C_DIV_BITS)  ||
                                   in_region(a, I2C_CTRL_BASE, I2C_CTRL_BITS) ||
                                   in_region(a, I2C_DATA_BASE, I2C_DATA_BITS);
            slave_hit[S_SPICFG]  = in_region(a, SPICFG_BASE, SPICFG_BITS);
            slave_hit[S_IPC]     = in_region(a, IPC_BASE,    IPC_BITS);
            slave_hit[S_MBOX]    = in_region(a, MBOX_BASE,   MBOX_BITS);
            slave_hit[S_DMA]     = in_region(a, DMA_BASE,    DMA_BITS);
            slave_hit[S_BOOT]    = in_region(a, BOOTSTS_BASE, BOOTSTS_BITS);
        end
    endfunction

    wire [NS-1:0] t0_dec = slave_hit(t0_ext_addr);
    wire [NS-1:0] t1_dec = slave_hit(t1_ext_addr);
    wire          t0_rom_dec = in_region(t0_ext_addr, BOOTROM_BASE, BOOTROM_BITS);
    wire          t1_rom_dec = in_region(t1_ext_addr, BOOTROM_BASE, BOOTROM_BITS);

    /* Tile 1's requests reach the arbiters only while core 1 runs, and while
     * a stop is pending only those an arbiter is already serving (m1_held):
     * the handshake described under "Core 1's run control". With core 1
     * running normally this is just t1_ext_valid. */
    wire [NS-1:0] t1_held;                        /* arbiter i is mid-transaction for tile 1 */
    wire [NS-1:0] t1_may   = {NS{core1_run}} & (core1_stopping ? t1_held : {NS{1'b1}});

    /* Peripheral ownership. The ten peripheral slaves are numbered like the
     * IPC block's ACCESS[d] (S_UART..S_SPICFG = d = 0..9); ACCESS[d] bit 0
     * lets core 0 reach slave d, bit 1 core 1. An access from a core whose
     * bit is 0 never reaches the slave's arbiter: below, it counts as
     * unmapped -- acknowledged at once, a read returns 0, a write changes
     * nothing, and that tile's BUSFAULT records it (ADDR/INFO of the access)
     * through ext_unmapped, exactly like an address nothing decodes. The IPC
     * block and the mailbox RAM are always open to both cores (they are what
     * the cores use to cooperate; the IPC block refuses by register on its
     * own). The boot ROM is not a shared slave and is not covered.
     *
     * Same rule as the stop handshake (t1_may above): a masked core 1 must
     * not start a shared access, but one an arbiter is already serving it
     * must be let finish, or the slave would be left holding an access
     * nobody is waiting for (see rtl/bus/arb2.v). So core 1's bit counts as set
     * while that slave's arbiter is mid-transaction for it (t1_held): a
     * core 0 write that revokes the bit takes effect for core 1's NEXT
     * access to that slave, never mid-access. Core 0 needs no such term:
     * only core 0 writes ACCESS, and its own write is not in flight while
     * it is stalled in a slave. The decision is made in the cycle the
     * access is presented, from registers only (ACCESS, t1_held), so it
     * adds an AND level to the hit path and no wait state.
     *
     * ACCESS resets to "core 0 only" for every peripheral, so single-core
     * firmware sees no difference, and ACCESS_LOCK (rtl/soc/ipc.v) freezes it
     * until reset. */
    wire [NS-1:0] t0_ok, t1_ok;
    genvar oi;
    generate
        for (oi = 0; oi < NS; oi = oi + 1) begin : own
            if (oi < 10) begin : dev
                assign t0_ok[oi] = ipc_access[2*oi];
                assign t1_ok[oi] = ipc_access[2*oi+1] || t1_held[oi];
            end else begin : open_
                assign t0_ok[oi] = 1'b1;
                assign t1_ok[oi] = 1'b1;
            end
        end
    endgenerate

    wire [NS-1:0] t0_pass = t0_dec & t0_ok;       /* decoded and allowed */
    wire [NS-1:0] t1_pass = t1_dec & t1_ok;
    wire [NS-1:0] t0_hit = t0_ext_valid ? t0_pass : {NS{1'b0}};
    wire [NS-1:0] t1_hit = t1_ext_valid ? (t1_pass & t1_may) : {NS{1'b0}};

    /* Anything unmapped is still acknowledged. Without this a stray access
     * stalls the core forever and looks identical to a dead clock.
     *
     * The tile's own regions (BRAM, heap, flash window, BUSFAULT) are not in
     * this list because they never reach the uncore: the tile masks them off
     * ext_valid, which is exactly what keeps BUSFAULT's own registers from
     * faulting. tN_unmapped goes back to tile N on ext_unmapped, and the
     * tile's BUSFAULT records it -- see rtl/soc/tile.v's header for why the
     * decision is made here but recorded there.
     *
     * Decided per tile and answered at once, with no arbiter: an unmapped
     * address is no shared slave, so there is nothing to take turns for,
     * and a core that strays never waits on the other. An address that
     * decodes to a slave the core is not allowed (t0_pass/t1_pass, above)
     * is answered the same way. */
    wire t0_unmapped = t0_ext_valid && !(|t0_pass) && !t0_rom_dec;
    wire t1_unmapped = t1_ext_valid && !(|t1_pass) && !t1_rom_dec;

    /* ---------------- shared-slave arbiters ---------------- */

    /* One rtl/bus/arb2.v per shared slave (see its header for the protocol):
     * two cores reaching different slaves proceed in parallel, two reaching
     * the same one alternate access by access, and a slave that stalls (a
     * UART/SPI/I2C data write, the mailbox RAM's registered read) stalls only
     * the core it is serving, while the other waits at that slave's arbiter
     * and nowhere else.
     *
     * One arbiter per slave rather than one in front of the whole uncore:
     * the single arbiter would be cheaper in muxes, but it would make core 1
     * wait out every one of core 0's multi-cycle accesses -- a byte on the
     * SD card's SPI1 at a slow divider stalls for microseconds -- even when
     * core 1 only wants its own display SPI or the IPC block, which defeats
     * the point of giving each core its own peripherals. The cost is one
     * address/wdata/wstrb mux per slave, kept small by forwarding only
     * SAW offset bits (the window was already matched per tile), and the
     * slaves that use only a few wdata bits keep only those after synthesis.
     *
     * s_* is each slave's side, packed one slave after another: slave i's
     * address is s_addr[i*SAW +: SAW] and so on. */
    localparam integer SAW = MBOX_BITS;      /* 13: the largest arbitrated window, the 8 KB mailbox RAM */

    wire [NS-1:0]     s_valid, s_ready, s_master;
    wire [NS-1:0]     s_dma;                 /* the granted transaction is the DMA engine's (arb3 slaves only) */
    wire [NS*SAW-1:0] s_addr;
    wire [NS*32-1:0]  s_wdata;
    wire [NS*4-1:0]   s_wstrb;
    wire [NS*32-1:0]  s_rdata;
    wire [NS-1:0]     t0_ready, t1_ready;    /* each slave's ready, back to the tile it serves */
    wire [NS-1:0]     t1_busy = s_valid & s_master & ~s_ready;   /* tile 1 granted, not yet answered */

    /* ---------------- the DMA engine as a bus master ---------------- */

    /* rtl/dma/dma.v is a third master of the shared slaves, but of three only: the
     * two SPI blocks (their TXW/RXW registers are what it moves data through)
     * and the mailbox RAM (what it moves it to and from). Its accesses are
     * decoded with the same slave_hit() the tiles use and checked against the
     * same ACCESS mask -- as the core that started the channel, dma_m_owner:
     * a channel started by a core that may not use SPI1 cannot reach SPI1 by
     * going through the DMA. The mailbox RAM is open to both cores, so it is
     * open to the engine. Everything else -- the DMA's own registers, the IPC
     * block, the other peripherals -- is out of its reach.
     *
     * An access that is not allowed is not forwarded to any arbiter: it is
     * answered at once, ready together with dma_refused, and the engine stops
     * the channel with an error. The same shape as a tile's unmapped access,
     * minus the BUSFAULT: no core made it, so no core's fault recorder takes it.
     * The engine's accesses never take a turn at an arbiter that is not in front
     * of an allowed slave, so a refused one cannot stall another master. */
    wire        dma_m_valid, dma_m_owner;
    wire [31:0] dma_m_addr, dma_m_wdata;
    wire [ 3:0] dma_m_wstrb;

    wire [NS-1:0] dma_dec = slave_hit(dma_m_addr);
    wire [NS-1:0] dma_ok;
    genvar di;
    generate
        for (di = 0; di < NS; di = di + 1) begin : dmaok
            if (di == S_SPI || di == S_SPI1)
                assign dma_ok[di] = ipc_access[2*di + dma_m_owner];
            else if (di == S_MBOX)
                assign dma_ok[di] = 1'b1;
            else
                assign dma_ok[di] = 1'b0;
        end
    endgenerate

    wire [NS-1:0] dma_pass    = dma_dec & dma_ok;
    /* An in-flight DMA transaction completes even if its owner's ACCESS
     * bit is revoked under it -- the same hold term t1_ok gets from
     * t1_held. Without it, a TXW/RXW write granted by one of the arb3's
     * would have its s_valid yanked mid-handshake (arb3 follows the
     * request, not the lock) and the SPI block would drop a half-queued
     * word. The engine's NEXT access is refused the normal way. */
    wire [NS-1:0] dma_held;
    wire [NS-1:0] dma_hit     = dma_m_valid ? (dma_pass | dma_held) : {NS{1'b0}};
    wire          dma_refused = dma_m_valid && !(|dma_pass) && !(|dma_held);
    wire [NS-1:0] dma_ready_v;                 /* each arbiter's answer to the engine */
    wire          dma_m_ready = (|dma_ready_v) || dma_refused;
    /* The slaves the engine's access resolves to this cycle: newly decoded,
     * or the one whose in-flight transaction the hold term keeps alive. */
    wire [NS-1:0] dma_seen = dma_pass | dma_held;

    reg  [31:0]   dma_m_rdata;
    integer       dri;
    always @* begin
        dma_m_rdata = 32'h0000_0000;
        for (dri = 0; dri < NS; dri = dri + 1)
            if (dma_seen[dri]) dma_m_rdata = dma_m_rdata | s_rdata[dri*32 +: 32];
    end

    genvar si;
    generate
        for (si = 0; si < NS; si = si + 1) begin : arb
            if (si == S_SPI || si == S_SPI1 || si == S_MBOX) begin : three
                /* a slave the DMA can reach: rtl/bus/arb3.v, the third master is
                 * the engine */
                arb3 #(.AW(SAW)) u (
                    .clk      (clk),
                    .resetn   (resetn),

                    .m0_valid (t0_hit[si]),
                    .m0_ready (t0_ready[si]),
                    .m0_addr  (t0_ext_addr[SAW-1:0]),
                    .m0_wdata (t0_ext_wdata),
                    .m0_wstrb (t0_ext_wstrb),

                    .m1_valid (t1_hit[si]),
                    .m1_ready (t1_ready[si]),
                    .m1_held  (t1_held[si]),
                    .m1_addr  (t1_ext_addr[SAW-1:0]),
                    .m1_wdata (t1_ext_wdata),
                    .m1_wstrb (t1_ext_wstrb),

                    .m2_valid (dma_hit[si]),
                    .m2_ready (dma_ready_v[si]),
                    .m2_held  (dma_held[si]),
                    .m2_addr  (dma_m_addr[SAW-1:0]),
                    .m2_wdata (dma_m_wdata),
                    .m2_wstrb (dma_m_wstrb),

                    .s_valid  (s_valid[si]),
                    .s_ready  (s_ready[si]),
                    .s_addr   (s_addr [si*SAW +: SAW]),
                    .s_wdata  (s_wdata[si*32  +: 32]),
                    .s_wstrb  (s_wstrb[si*4   +: 4]),
                    .s_master (s_master[si]),
                    .s_dma    (s_dma[si])
                );
            end else begin : two
                assign dma_ready_v[si] = 1'b0;
                assign dma_held[si]     = 1'b0;
                assign s_dma[si]        = 1'b0;
                arb2 #(.AW(SAW)) u (
                    .clk      (clk),
                    .resetn   (resetn),

                    .m0_valid (t0_hit[si]),
                    .m0_ready (t0_ready[si]),
                    .m0_addr  (t0_ext_addr[SAW-1:0]),
                    .m0_wdata (t0_ext_wdata),
                    .m0_wstrb (t0_ext_wstrb),

                    .m1_valid (t1_hit[si]),
                    .m1_ready (t1_ready[si]),
                    .m1_held  (t1_held[si]),
                    .m1_addr  (t1_ext_addr[SAW-1:0]),
                    .m1_wdata (t1_ext_wdata),
                    .m1_wstrb (t1_ext_wstrb),

                    .s_valid  (s_valid[si]),
                    .s_ready  (s_ready[si]),
                    .s_addr   (s_addr [si*SAW +: SAW]),
                    .s_wdata  (s_wdata[si*32  +: 32]),
                    .s_wstrb  (s_wstrb[si*4   +: 4]),
                    .s_master (s_master[si])
                );
            end
        end
    endgenerate

    /* Each slave's side of its arbiter, by name. The address is rebuilt to
     * a full 32-bit one from the slave's constant base and the forwarded
     * offset bits, so the register sub-decodes below can keep using
     * in_region() on the same BASE/BITS table as the per-tile decode: the
     * constant upper bits fold away and only the offset bits remain. */
    wire        uart_v     = s_valid[S_UART];
    wire [31:0] uart_a     = {UART_BASE[31:PSLOT_BITS], s_addr[S_UART*SAW +: PSLOT_BITS]};
    wire [31:0] uart_wd    = s_wdata[S_UART*32 +: 32];
    wire [ 3:0] uart_ws    = s_wstrb[S_UART*4  +: 4];
    wire        uart_wr    = |uart_ws;

    wire        led_v      = s_valid[S_LED];
    wire [ 5:0] led_a      = s_addr [S_LED*SAW +: 6];
    wire [31:0] led_wd     = s_wdata[S_LED*32 +: 32];
    wire [ 3:0] led_ws     = s_wstrb[S_LED*4  +: 4];

    wire        sw_v       = s_valid[S_SW];
    wire [ 5:0] sw_a       = s_addr [S_SW*SAW +: 6];
    wire [31:0] sw_wd      = s_wdata[S_SW*32  +: 32];
    wire [ 3:0] sw_ws      = s_wstrb[S_SW*4   +: 4];

    wire        btn_v      = s_valid[S_BTN];
    wire [ 5:0] btn_a      = s_addr [S_BTN*SAW +: 6];
    wire [31:0] btn_wd     = s_wdata[S_BTN*32  +: 32];
    wire [ 3:0] btn_ws     = s_wstrb[S_BTN*4   +: 4];

    wire        seg7_v     = s_valid[S_SEG7];
    wire [31:0] seg7_wd    = s_wdata[S_SEG7*32 +: 32];
    wire [ 3:0] seg7_ws    = s_wstrb[S_SEG7*4  +: 4];

    wire        spi_v      = s_valid[S_SPI];
    wire [31:0] spi_a      = {SPI_BASE[31:PSLOT_BITS], s_addr[S_SPI*SAW +: PSLOT_BITS]};
    wire [31:0] spi_wd     = s_wdata[S_SPI*32 +: 32];
    wire [ 3:0] spi_ws     = s_wstrb[S_SPI*4  +: 4];
    wire        spi_wr     = |spi_ws;

    wire        spi1_v     = s_valid[S_SPI1];
    wire [31:0] spi1_a     = {SPI1_BASE[31:PSLOT_BITS], s_addr[S_SPI1*SAW +: PSLOT_BITS]};
    wire [31:0] spi1_wd    = s_wdata[S_SPI1*32 +: 32];
    wire [ 3:0] spi1_ws    = s_wstrb[S_SPI1*4  +: 4];
    wire        spi1_wr    = |spi1_ws;

    wire        ja_gpio_v  = s_valid[S_JA_GPIO];
    wire [ 5:0] ja_gpio_a  = s_addr [S_JA_GPIO*SAW +: 6];
    wire [31:0] ja_gpio_wd = s_wdata[S_JA_GPIO*32 +: 32];
    wire [ 3:0] ja_gpio_ws = s_wstrb[S_JA_GPIO*4  +: 4];


    wire        i2c_v      = s_valid[S_I2C];
    wire [31:0] i2c_a      = {I2C_BASE[31:PSLOT_BITS], s_addr[S_I2C*SAW +: PSLOT_BITS]};
    wire [31:0] i2c_wd     = s_wdata[S_I2C*32 +: 32];
    wire [ 3:0] i2c_ws     = s_wstrb[S_I2C*4  +: 4];
    wire        i2c_wr     = |i2c_ws;

    wire        spicfg_v   = s_valid[S_SPICFG];
    wire [31:0] spicfg_wd  = s_wdata[S_SPICFG*32 +: 32];
    wire [ 3:0] spicfg_ws  = s_wstrb[S_SPICFG*4  +: 4];

    /* BOOTSTS: read-only, so only the offset matters (+0x0 flag, +0x4 entry).
     * The flag reads 0 until the FSM decides and sets it. */
    wire        boot_v     = s_valid[S_BOOT];
    wire        boot_a_hi  = s_addr [S_BOOT*SAW + 2];

    wire        ipc_v      = s_valid[S_IPC];
    wire [11:0] ipc_a      = s_addr [S_IPC*SAW +: IPC_BITS];
    wire [31:0] ipc_wd     = s_wdata[S_IPC*32 +: 32];
    wire [ 3:0] ipc_ws     = s_wstrb[S_IPC*4  +: 4];
    wire        ipc_m      = s_master[S_IPC];

    wire        dma_v      = s_valid[S_DMA];
    wire [ 7:0] dma_a      = s_addr [S_DMA*SAW +: DMA_BITS];
    wire [31:0] dma_wd     = s_wdata[S_DMA*32 +: 32];
    wire [ 3:0] dma_ws     = s_wstrb[S_DMA*4  +: 4];
    wire        dma_mst    = s_master[S_DMA];

    wire        mbox_v     = s_valid[S_MBOX];
    wire [31:0] mbox_a     = {MBOX_BASE[31:MBOX_BITS], s_addr[S_MBOX*SAW +: MBOX_BITS]};
    wire [31:0] mbox_wd    = s_wdata[S_MBOX*32 +: 32];
    wire [ 3:0] mbox_ws    = s_wstrb[S_MBOX*4  +: 4];

    /* Register selects inside the multi-register slaves. The slave's bit
     * in slave_hit() was already exact, so these only tell its registers
     * apart. UART_BASE + 0x8 and SPI/SPI1/I2C_BASE + 0xC never get this
     * far (see slave_hit()). */
    wire uart_div_sel  = uart_v && in_region(uart_a, UART_BASE + 32'h0, UART_BITS);
    wire uart_dat_sel  = uart_v && in_region(uart_a, UART_BASE + 32'h4, UART_BITS);
    wire spi_div_sel   = spi_v  && in_region(spi_a,  SPI_DIV_BASE,  SPI_DIV_BITS);
    wire spi_ctrl_sel  = spi_v  && in_region(spi_a,  SPI_CTRL_BASE, SPI_CTRL_BITS);
    wire spi_data_sel  = spi_v  && in_region(spi_a,  SPI_DATA_BASE, SPI_DATA_BITS);
    wire spi_stat_sel  = spi_v  && in_region(spi_a,  SPI_STAT_BASE, SPI_STAT_BITS);
    wire spi_txw_sel   = spi_v  && in_region(spi_a,  SPI_TXW_BASE,  SPI_TXW_BITS);
    wire spi_rxn_sel   = spi_v  && in_region(spi_a,  SPI_RXN_BASE,  SPI_RXN_BITS);
    wire spi_rxw_sel   = spi_v  && in_region(spi_a,  SPI_RXW_BASE,  SPI_RXW_BITS);
    wire spi1_div_sel  = spi1_v && in_region(spi1_a, SPI1_DIV_BASE,  SPI1_DIV_BITS);
    wire spi1_ctrl_sel = spi1_v && in_region(spi1_a, SPI1_CTRL_BASE, SPI1_CTRL_BITS);
    wire spi1_data_sel = spi1_v && in_region(spi1_a, SPI1_DATA_BASE, SPI1_DATA_BITS);
    wire spi1_stat_sel = spi1_v && in_region(spi1_a, SPI1_STAT_BASE, SPI1_STAT_BITS);
    wire spi1_txw_sel  = spi1_v && in_region(spi1_a, SPI1_TXW_BASE,  SPI1_TXW_BITS);
    wire spi1_rxn_sel  = spi1_v && in_region(spi1_a, SPI1_RXN_BASE,  SPI1_RXN_BITS);
    wire spi1_rxw_sel  = spi1_v && in_region(spi1_a, SPI1_RXW_BASE,  SPI1_RXW_BITS);
    wire i2c_div_sel   = i2c_v  && in_region(i2c_a,  I2C_DIV_BASE,  I2C_DIV_BITS);
    wire i2c_ctrl_sel  = i2c_v  && in_region(i2c_a,  I2C_CTRL_BASE, I2C_CTRL_BITS);
    wire i2c_data_sel  = i2c_v  && in_region(i2c_a,  I2C_DATA_BASE, I2C_DATA_BITS);

    /* ---------------- boot ROM ---------------- */

    /* Read-only and dual-ported (rtl/soc/bootrom.v): tile 0 reads through port 0,
     * tile 1 through port 1, each straight from its own ext_* port with no
     * arbiter, so neither core ever waits for the other's fetch. Writes into
     * the window are dropped but still acknowledged immediately, mirroring
     * the flash window; only reads use the registered ready, one cycle after
     * the access is presented (the ROM's registered read data).
     *
     * Tile 1's port is live only while core 1 runs, like its shared-slave
     * requests (see "Core 1's run control"): its stub is the one thing that
     * ever reads the ROM through port 1. */
    wire        t0_rom_sel = t0_ext_valid && t0_rom_dec;
    wire        t1_rom_sel = t1_ext_valid && t1_rom_dec && core1_run;
    wire        t0_rom_wr  = |t0_ext_wstrb;
    wire        t1_rom_wr  = |t1_ext_wstrb;
    wire [31:0] rom_rdata0, rom_rdata1;
    reg         rom_ready0, rom_ready1;

    bootrom #(.BOOTROM_INIT(BOOTROM_INIT)) brom (
        .clk    (clk),
        .sel0   (t0_rom_sel),
        .addr0  (t0_ext_addr),
        .rdata0 (rom_rdata0),
        .sel1   (t1_rom_sel),
        .addr1  (t1_ext_addr),
        .rdata1 (rom_rdata1)
    );

    always @(posedge clk) begin
        if (!resetn) begin
            rom_ready0 <= 1'b0;
            rom_ready1 <= 1'b0;
        end else begin
            rom_ready0 <= t0_rom_sel && !t0_rom_wr && !rom_ready0;
            rom_ready1 <= t1_rom_sel && !t1_rom_wr && !rom_ready1;
        end
    end

    wire t0_rom_ready = t0_rom_sel && (t0_rom_wr ? 1'b1 : rom_ready0);
    wire t1_rom_ready = t1_rom_sel && (t1_rom_wr ? 1'b1 : rom_ready1);

    /* ---------------- mailbox RAM ---------------- */

    /* 8 KB shared by both cores (two RAMB36, the same rtl/mem/bram.v as the
     * tiles' private memories, byte write enables): the firmware's .shared
     * and .shared_bss sections (fw/sdk/picorv32/picorv_soc.ld).
     * Behind its own arbiter like every shared slave, so one access is
     * served at a time and an aligned 32-bit access is atomic; each takes
     * two cycles (the registered read), and the arbiter's `locked` keeps the
     * grant on the same master until mbox_ready completes it -- the same
     * argument as the tiles' own BRAM ready, one wait state, which also
     * makes the ready that answers a presented access safe to be a register:
     * it is low again in the cycle after the handshake, before the other
     * master can be granted. A write lands in the first cycle and again in
     * the second (the address and data are held until the handshake),
     * harmlessly, since nobody else is served in between.
     *
     * The array is never cleared by a reset (it is a block RAM); the
     * firmware's core 0 start-up initialises it. */
    wire [31:0] mbox_rdata;
    reg         mbox_ready;

    bram #(.WORDS(1 << (MBOX_BITS - 2))) mbox (
        .clk   (clk),
        .sel   (mbox_v),
        .addr  (mbox_a),
        .wdata (mbox_wd),
        .wstrb (mbox_ws),
        .rdata (mbox_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) mbox_ready <= 1'b0;
        else         mbox_ready <= mbox_v && !mbox_ready;
    end

    /* ---------------- DMA engine ---------------- */

    /* rtl/dma/dma.v: four channels, registers behind their own arb2 (S_DMA, open to
     * both cores) and a bus-master port that reaches the two SPI blocks and the
     * mailbox RAM through rtl/bus/arb3.v (see "the DMA engine as a bus master"). The
     * data requests are the SPI FIFOs' levels. A finished channel's interrupt
     * is IRQ 8 of the core that started it (tile0_irq/tile1_irq above). */
    wire [31:0] dma_rdata;

    dma dma_i (
        .clk        (clk),
        .resetn     (resetn),

        .reg_valid  (dma_v),
        .reg_addr   (dma_a),
        .reg_wdata  (dma_wd),
        .reg_wstrb  (dma_ws),
        .reg_master (dma_mst),
        .reg_rdata  (dma_rdata),

        .m_valid    (dma_m_valid),
        .m_addr     (dma_m_addr),
        .m_wdata    (dma_m_wdata),
        .m_wstrb    (dma_m_wstrb),
        .m_owner    (dma_m_owner),
        .m_ready    (dma_m_ready),
        .m_refused  (dma_refused),
        .m_rdata    (dma_m_rdata),

        .dreq       ({spi1_dreq_rx_ready, spi1_dreq_tx_room, spi_dreq_rx_ready, spi_dreq_tx_room}),
        .core1_run  (core1_run),
        .irq        (dma_irq)
    );

    /* ---------------- QSPI flash controller ---------------- */

    /* The flash window's read-only caches are in the tiles; only their
     * misses (fc0_sp_*, fc1_sp_*) arrive here, already as offsets inside the
     * 2 MB window. Writes into the window are dropped and acknowledged by
     * the tile and never get this far. */

    /* ---------------- the hardware ISP bootloader ----------------
     * docs/boot-fsm-design.md, as built. From reset it owns the board:
     * the tiles are held (boot_release below), it drives the UART and the
     * SPICFG bitbang through the muxes its boot_active selects, and it
     * releases core 0 into the trampoline only after the boot decision --
     * a valid canary or a window timeout with a programmed app. There is
     * no firmware bootloader any more; the ROM holds only the trampoline
     * and core 1's stub (fw/boot/trampoline.S). */
    wire        boot_active;
    wire        boot_release;
    wire        boot_flag;
    wire [31:0] boot_entry;
    wire [15:0] boot_leds;
    wire [ 3:0] fsm_cfg_we;
    wire [31:0] fsm_cfg_di;
    wire        fsm_ser_tx;

    bootfsm #(
        .UART_DIV          (48),
        .BOOT_WINDOW_CYCLES(BOOT_WINDOW_CYCLES)
    ) u (
        .clk         (clk),
        .resetn      (resetn),
        .ser_rx      (ser_rx),
        .ser_tx       (fsm_ser_tx),
        .boot_active  (boot_active),
        .cpu_release  (boot_release),
        .boot_leds    (boot_leds),
        .cfg_we       (fsm_cfg_we),
        .cfg_di       (fsm_cfg_di),
        .cfg_do       (spicfg_do),
        .boot_flag    (boot_flag),
        .boot_entry   (boot_entry)
    );

    wire [31:0] spicfg_do;

    /* One flash controller, two caches: rtl/bus/arb_flash.v grants spimemio to
     * one miss port at a time, round robin, holding the grant for a whole
     * line fill (see its header). With tile1 held in reset fc1_sp_valid
     * never rises, and an uncontested request passes the arbiter in the
     * same cycle, so tile0's misses see exactly the timing they had with
     * its cache wired straight to spimemio. */
    wire                  flash_valid;
    wire                  flash_ready;
    wire [FLASH_BITS-1:0] flash_addr;
    wire [31:0]           flash_rdata;

    arb_flash #(.AW(FLASH_BITS)) flash_arb (
        .clk      (clk),
        .resetn   (resetn),

        .m0_valid (fc0_sp_valid),
        .m0_ready (fc0_sp_ready),
        .m0_addr  (fc0_sp_addr),

        .m1_valid (fc1_sp_valid),
        .m1_ready (fc1_sp_ready),
        .m1_addr  (fc1_sp_addr),

        .m_rdata  (fc_sp_rdata),

        .s_valid  (flash_valid),
        .s_ready  (flash_ready),
        .s_addr   (flash_addr),
        .s_rdata  (flash_rdata)
    );

    /* 4 MB QSPI flash device on the Basys 3 -- the "-size 4" of the
     * bitstream-only image flow/vivado/mcs.tcl packs. Only used by the
     * elaboration-time guard below. */
    localparam [31:0] FLASH_DEVICE_BYTES = 32'h0040_0000;

    /* FLASH_PHYS_BASE must be aligned to the 2 MB window (FLASH_BITS), and
     * base+window must not run past the 4 MB device -- both are exactly the
     * conditions that make "+" and "|" interchangeable just below. Elaborated
     * once, so a hand-edited default here is still caught at elaboration
     * time even though nothing cross-checks it against the Makefile/linker
     * script any more. */
    initial begin
        if (FLASH_PHYS_BASE[20:0] != 21'b0)
            $error("soc: FLASH_PHYS_BASE (0x%08h) is not 2MB-aligned", FLASH_PHYS_BASE);
        if (FLASH_PHYS_BASE + (32'h1 << FLASH_BITS) > FLASH_DEVICE_BYTES)
            $error("soc: FLASH_PHYS_BASE (0x%08h) + window (0x%08h) overflows the 4MB flash device",
                   FLASH_PHYS_BASE, (32'h1 << FLASH_BITS));
    end

    /* Each core's reset address (passed into its tile above) is an address
     * INTO the boot ROM region in the decode table, so an edit to one that is
     * not mirrored in the other is the failure this design cannot survive:
     * the core would reset into the unmapped catch-all and read zeros
     * forever. picorv_soc.ld asserts its own layout, but nothing on the
     * firmware side ties PROGADDR_RESET to the bootloader ELF any more (that
     * used to be a mechanical check-irq target); this elaboration-time guard
     * is what still ties it to the region here. Elaborated once, alongside
     * the flash guards above. PROGADDR_IRQ and STACKADDR are guarded the
     * same way in rtl/soc/tile.v, against the tile's BRAM. */
    initial begin
        if (!in_region(PROGADDR_RESET_L, BOOTROM_BASE, BOOTROM_BITS))
            $error("soc: PROGADDR_RESET (0x%08h) is outside the boot ROM region (0x%08h, %0d bits)",
                   PROGADDR_RESET_L, BOOTROM_BASE, BOOTROM_BITS);
        if (!in_region(PROGADDR_RESET_C1, BOOTROM_BASE, BOOTROM_BITS))
            $error("soc: core 1 PROGADDR_RESET (0x%08h) is outside the boot ROM region (0x%08h, %0d bits)",
                   PROGADDR_RESET_C1, BOOTROM_BASE, BOOTROM_BITS);
    end

    spimemio flash (
        .clk    (clk),
        .resetn (resetn),
        .valid  (flash_valid),
        .ready  (flash_ready),
        /* Physical flash address = FLASH_PHYS_BASE + the CPU-relative
         * flash-window offset. FLASH_PHYS_BASE is 2MB-aligned (guarded
         * above) and flash_addr is always < 2MB, so a bitwise OR would give
         * the identical result here -- "+" is used because it reads as
         * "base plus offset" without asking the reader to first confirm the
         * two operands' bit ranges never overlap. */
        .addr   (FLASH_PHYS_BASE[23:0] + {3'b000, flash_addr}),
        .rdata  (flash_rdata),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (flash_io0_oe), .flash_io1_oe (flash_io1_oe),
        .flash_io2_oe (flash_io2_oe), .flash_io3_oe (flash_io3_oe),
        .flash_io0_do (flash_io0_do), .flash_io1_do (flash_io1_do),
        .flash_io2_do (flash_io2_do), .flash_io3_do (flash_io3_do),
        .flash_io0_di (flash_io0_di), .flash_io1_di (flash_io1_di),
        .flash_io2_di (flash_io2_di), .flash_io3_di (flash_io3_di),

        .cfgreg_we (boot_active ? fsm_cfg_we : (spicfg_v ? spicfg_ws : 4'b0000)),
        .cfgreg_di (boot_active ? fsm_cfg_di : spicfg_wd),
        .cfgreg_do (spicfg_do)
    );

    /* ---------------- LEDs ---------------- */

    /* rtl/gpio/gpio.v, WIDTH=16 -- the one GPIO block every plain pin uses, here
     * wired to LD0..LD15: every pin may drive and resets to an output (an LED
     * pad is output-only, so there is nothing to set up), and pins_i is the
     * block's own output, so IN reads back what is driven. */
    wire [31:0] led_rdata;
    wire [15:0] led_oe;                /* an LED pad cannot be an input: unused */

    /* The LED pins are the CPU's GPIO block's -- except while the hardware
     * bootloader owns the board, where its LD14 pattern takes the pins (the
     * CPU block is in reset, driving zeros, anyway). */
    wire [15:0] led_pins;
    assign leds = boot_active ? boot_leds : led_pins;

    gpio #(
        .WIDTH(16), .OE_MASK(32'hFFFF), .DIR_RESET(32'hFFFF), .DEBOUNCE_CYCLES(0)
    ) led (
        .clk    (clk),
        .resetn (resetn),
        .sel    (led_v),
        .addr   (led_a),
        .wstrb  (led_ws),
        .wdata  (led_wd),
        .rdata  (led_rdata),
        .pins_o (led_pins),
        .pins_oe(led_oe),
        .pins_i (led_pins),
        .irq    ()
    );

    /* ---------------- switches / buttons (gpio) ---------------- */

    /* The same block, with no pin able to drive (OE_MASK 0: a switch pad is
     * input-only) and the 10 ms debounce: pins_i is the pad, and the output
     * side is unused. */
    wire [31:0] sw_rdata, btn_rdata;
    wire [15:0] sw_o,  sw_oe;
    wire [ 3:0] btn_o, btn_oe;

    gpio #(
        .WIDTH(16), .OE_MASK(32'h0), .DIR_RESET(32'h0),
        .DEBOUNCE_CYCLES(GPIO_SAMPLE_CYCLES)
    ) switches (
        .clk    (clk),
        .resetn (resetn),
        .sel    (sw_v),
        .addr   (sw_a),
        .wstrb  (sw_ws),
        .wdata  (sw_wd),
        .rdata  (sw_rdata),
        .pins_o (sw_o),
        .pins_oe(sw_oe),
        .pins_i (sw),
        .irq    (sw_irq)
    );

    gpio #(
        .WIDTH(4), .OE_MASK(32'h0), .DIR_RESET(32'h0),
        .DEBOUNCE_CYCLES(GPIO_SAMPLE_CYCLES)
    ) buttons (
        .clk    (clk),
        .resetn (resetn),
        .sel    (btn_v),
        .addr   (btn_a),
        .wstrb  (btn_ws),
        .wdata  (btn_wd),
        .rdata  (btn_rdata),
        .pins_o (btn_o),
        .pins_oe(btn_oe),
        .pins_i (btn),
        .irq    (btn_irq)
    );

    /* ---------------- 7-segment display ---------------- */

    /* One RW register (DATA: one raw segment byte per digit, bit 7 = DP);
     * the scan and multiplexing live in rtl/seg7/seg7.v, driven by the default
     * SCAN_CYCLES (1 ms per digit at 50 MHz). What a digit looks like is
     * firmware's: fw/devices/seg7/. */
    wire [31:0] seg7_rdata;

    seg7 seg7_i (
        .clk    (clk),
        .resetn (resetn),
        .sel    (seg7_v),
        .wstrb  (seg7_ws),
        .wdata  (seg7_wd),
        .rdata  (seg7_rdata),

        .seg_n (seg_n),
        .an_n  (an_n)
    );

    /* ---------------- SPI master (Pmod JA) ---------------- */

    /* Three independently-decoded registers, same reg_*_we/di/do shape as
     * simpleuart below -- see rtl/spi/spi_master.v for why that (rather than
     * gpio.v's single sel+addr) is what lets SPI_BASE+0xC stay
     * genuinely undecoded. reg_data_wait blocks mem_ready for the DATA
     * write's whole 8-bit transfer, exactly like uart_dat_wait does for
     * UART's DATA. */
    wire [31:0] spi_div_do;
    wire [31:0] spi_ctrl_do;
    wire [31:0] spi_data_do;
    wire        spi_data_wait;
    wire [31:0] spi_stat_do;
    wire [31:0] spi_txw_do;
    wire        spi_txw_wait;
    wire [31:0] spi_rxn_do;
    wire [31:0] spi_rxw_do;
    wire        spi_rxw_wait;

    spi_master spi (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (spi_div_sel && spi_wr ? spi_ws : 4'b0000),
        .reg_div_di (spi_wd),
        .reg_div_do (spi_div_do),

        .reg_ctrl_we (spi_ctrl_sel && spi_wr ? spi_ws : 4'b0000),
        .reg_ctrl_di (spi_wd),
        .reg_ctrl_do (spi_ctrl_do),

        .reg_data_we   (spi_data_sel && spi_wr),
        .reg_data_di   (spi_wd),
        .reg_data_re   (spi_data_sel && !spi_wr),
        .reg_data_do   (spi_data_do),
        .reg_data_wait (spi_data_wait),

        .reg_stat_do (spi_stat_do),
        .dreq_tx_room  (spi_dreq_tx_room),
        .dreq_rx_ready (spi_dreq_rx_ready),

        .reg_txw_we   (spi_txw_sel && spi_wr ? spi_ws : 4'b0000),
        .reg_txw_di   (spi_wd),
        .reg_txw_do   (spi_txw_do),
        .reg_txw_wait (spi_txw_wait),

        .reg_rxn_we (spi_rxn_sel && spi_wr ? spi_ws : 4'b0000),
        .reg_rxn_di (spi_wd),
        .reg_rxn_do (spi_rxn_do),

        .reg_rxw_re   (spi_rxw_sel && !spi_wr),
        .reg_rxw_do   (spi_rxw_do),
        .reg_rxw_wait (spi_rxw_wait),

        .spi_sck  (spi_sck),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .spi_cs_n (spi_cs_n)
    );

    /* ---------------- SPI master #2 (Pmod JB) ---------------- */

    /* Second, independent instance of the same rtl/spi/spi_master.v block as
     * above, decoded at SPI1_BASE and wired out to Pmod JB in board/basys3/top.v --
     * its own bus, own shift engine, own CS bit. */
    wire [31:0] spi1_div_do;
    wire [31:0] spi1_ctrl_do;
    wire [31:0] spi1_data_do;
    wire        spi1_data_wait;
    wire [31:0] spi1_stat_do;
    wire [31:0] spi1_txw_do;
    wire        spi1_txw_wait;
    wire [31:0] spi1_rxn_do;
    wire [31:0] spi1_rxw_do;
    wire        spi1_rxw_wait;

    spi_master spi1 (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (spi1_div_sel && spi1_wr ? spi1_ws : 4'b0000),
        .reg_div_di (spi1_wd),
        .reg_div_do (spi1_div_do),

        .reg_ctrl_we (spi1_ctrl_sel && spi1_wr ? spi1_ws : 4'b0000),
        .reg_ctrl_di (spi1_wd),
        .reg_ctrl_do (spi1_ctrl_do),

        .reg_data_we   (spi1_data_sel && spi1_wr),
        .reg_data_di   (spi1_wd),
        .reg_data_re   (spi1_data_sel && !spi1_wr),
        .reg_data_do   (spi1_data_do),
        .reg_data_wait (spi1_data_wait),

        .reg_stat_do (spi1_stat_do),
        .dreq_tx_room  (spi1_dreq_tx_room),
        .dreq_rx_ready (spi1_dreq_rx_ready),

        .reg_txw_we   (spi1_txw_sel && spi1_wr ? spi1_ws : 4'b0000),
        .reg_txw_di   (spi1_wd),
        .reg_txw_do   (spi1_txw_do),
        .reg_txw_wait (spi1_txw_wait),

        .reg_rxn_we (spi1_rxn_sel && spi1_wr ? spi1_ws : 4'b0000),
        .reg_rxn_di (spi1_wd),
        .reg_rxn_do (spi1_rxn_do),

        .reg_rxw_re   (spi1_rxw_sel && !spi1_wr),
        .reg_rxw_do   (spi1_rxw_do),
        .reg_rxw_wait (spi1_rxw_wait),

        .spi_sck  (spi1_sck),
        .spi_mosi (spi1_mosi),
        .spi_miso (spi1_miso),
        .spi_cs_n (spi1_cs_n)
    );

    /* ---------------- display GPIO (Pmod JA) ---------------- */

    /* rtl/gpio/gpio.v, a 2-bit instance for Pmod JA: bit0 DC, bit1 RST for an
     * attached display (e.g. ST7789). Output-only pads, so both pins may
     * drive and reset to outputs, and pins_i is the block's own output. */
    wire [31:0] ja_gpio_rdata;
    wire [ 1:0] ja_gpio_o, ja_gpio_oe;

    gpio #(
        .WIDTH(2), .OE_MASK(32'h3), .DIR_RESET(32'h3), .DEBOUNCE_CYCLES(0)
    ) ja_gpio (
        .clk    (clk),
        .resetn (resetn),
        .sel    (ja_gpio_v),
        .addr   (ja_gpio_a),
        .wstrb  (ja_gpio_ws),
        .wdata  (ja_gpio_wd),
        .rdata  (ja_gpio_rdata),
        .pins_o (ja_gpio_o),
        .pins_oe(ja_gpio_oe),
        .pins_i (ja_gpio_o),
        .irq    ()
    );
    assign {ja_gpio_rst, ja_gpio_dc} = ja_gpio_o;

    /* ---------------- I2C master (Pmod JB top row) ---------------- */

    /* rtl/i2c/i2c_master.v -- three independently-decoded registers, same
     * reg_*_we/di/do shape as SPI above, plus a DATA-style blocking
     * contract on BOTH the CTRL (START/STOP pulses) and DATA (byte
     * write/read) registers -- see rtl/i2c/i2c_master.v's header comment. */
    wire [31:0] i2c_div_do;
    wire [31:0] i2c_ctrl_do;
    wire        i2c_ctrl_wait;
    wire [31:0] i2c_data_do;
    wire        i2c_data_wait;

    i2c_master i2c (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (i2c_div_sel && i2c_wr ? i2c_ws : 4'b0000),
        .reg_div_di (i2c_wd),
        .reg_div_do (i2c_div_do),

        .reg_ctrl_we   (i2c_ctrl_sel && i2c_wr ? i2c_ws : 4'b0000),
        .reg_ctrl_di   (i2c_wd),
        .reg_ctrl_do   (i2c_ctrl_do),
        .reg_ctrl_wait (i2c_ctrl_wait),

        .reg_data_we   (i2c_data_sel && i2c_wr),
        .reg_data_re   (i2c_data_sel && !i2c_wr),
        .reg_data_di   (i2c_wd),
        .reg_data_do   (i2c_data_do),
        .reg_data_wait (i2c_data_wait),

        .i2c_scl_oe (i2c_scl_oe),
        .i2c_sda_oe (i2c_sda_oe),
        .i2c_sda_i  (i2c_sda_i)
    );

    /* ---------------- UART ---------------- */

    /* simpleuart itself only ever had DIV and DATA -- there is no STATUS
     * port to wire up here. reg_div_we/reg_dat_we/reg_dat_re are kept as two
     * separate selects (uart_div_sel, uart_dat_sel) rather than merged into
     * one uart_sel, because their handshakes differ: reg_dat_wait gates
     * mem_ready for DATA only, DIV is always single-cycle. UART_BASE+0x8
     * (STATUS) has no sel at all -- see the UART_BASE comment above. */
    wire [31:0] uart_div_do;
    wire [31:0] uart_dat_do;
    wire        uart_dat_wait;

    /* The CPU's UART line, muxed against the hardware bootloader's own
     * private UART while boot owns the board. */
    wire cpu_ser_tx;

    simpleuart uart (
        .clk    (clk),
        .resetn (resetn),
        .ser_tx (cpu_ser_tx),
        .ser_rx (ser_rx),

        .reg_div_we (uart_div_sel && uart_wr ? uart_ws : 4'b0000),
        .reg_div_di (uart_wd),
        .reg_div_do (uart_div_do),

        .reg_dat_we   (uart_dat_sel && uart_wr),
        .reg_dat_re   (uart_dat_sel && !uart_wr),
        .reg_dat_di   (uart_wd),
        .reg_dat_do   (uart_dat_do),
        .reg_dat_wait (uart_dat_wait)
    );

    /* ---------------- IPC block ---------------- */

    /* rtl/soc/ipc.v: CORE_ID, the 16 hardware locks, the two FIFOs, the
     * doorbell, core 1's run control and the ownership registers (ACCESS and
     * IRQ_ROUTE, enforced in "Peripheral ownership" and in tile0_irq/
     * tile1_irq above). Always ready in
     * the cycle it is granted; ipc_err refuses an access, and goes back on
     * the requesting tile's ext_unmapped below. */
    wire [31:0] ipc_rdata;
    wire        ipc_ready;
    wire        ipc_err;
    wire [31:0] core1_entry;          /* read by core 1's boot-ROM stub over the bus, not through this wire */

    ipc #(.N_DEV(10)) ipc_i (
        .clk         (clk),
        .resetn      (resetn),

        .valid       (ipc_v),
        .master      (ipc_m),
        .addr        (ipc_a),
        .wdata       (ipc_wd),
        .wstrb       (ipc_ws),
        .ready       (ipc_ready),
        .rdata       (ipc_rdata),
        .err         (ipc_err),

        .core1_run   (core1_run),
        .core1_stopping (core1_stopping),
        .c1_idle     (!(|t1_busy)),
        .core1_entry (core1_entry),

        .irq_fifo    (ipc_irq_fifo),
        .irq_db      (ipc_irq_db),

        .irq_route   (ipc_irq_route),
        .access      (ipc_access),
        .access_lock (ipc_access_lock)
    );

    /* ---------------- slave replies ---------------- */

    /* Each slave's ready (to its arbiter, which passes it to the master it
     * is serving) and read data, by slave index. Every wait state a slave
     * has today (UART/SPI/I2C data) is here unchanged; the arbiter adds none
     * of its own. */
    assign s_ready[S_UART]    = uart_dat_sel ? !uart_dat_wait : 1'b1;
    assign s_ready[S_LED]     = 1'b1;
    assign s_ready[S_SW]      = 1'b1;
    assign s_ready[S_BTN]     = 1'b1;
    assign s_ready[S_SEG7]    = 1'b1;
    assign s_ready[S_SPI]     = spi_data_sel ? !spi_data_wait :
                                spi_txw_sel  ? !spi_txw_wait  :
                                spi_rxw_sel  ? !spi_rxw_wait  : 1'b1;
    assign s_ready[S_SPI1]    = spi1_data_sel ? !spi1_data_wait :
                                spi1_txw_sel  ? !spi1_txw_wait  :
                                spi1_rxw_sel  ? !spi1_rxw_wait  : 1'b1;
    assign s_ready[S_JA_GPIO] = 1'b1;
    assign s_ready[S_I2C]     = i2c_ctrl_sel ? !i2c_ctrl_wait :
                                i2c_data_sel ? !i2c_data_wait : 1'b1;
    assign s_ready[S_SPICFG]  = 1'b1;
    assign s_ready[S_IPC]     = ipc_ready;
    assign s_ready[S_MBOX]    = mbox_ready;
    assign s_ready[S_DMA]     = 1'b1;
    assign s_ready[S_BOOT]    = 1'b1;   /* RO, no wait states */

    assign s_rdata[S_UART*32    +: 32] = uart_dat_sel ? uart_dat_do : uart_div_do;
    assign s_rdata[S_LED*32     +: 32] = led_rdata;
    assign s_rdata[S_SW*32      +: 32] = sw_rdata;
    assign s_rdata[S_BTN*32     +: 32] = btn_rdata;
    assign s_rdata[S_SEG7*32    +: 32] = seg7_rdata;
    assign s_rdata[S_SPI*32     +: 32] = spi_data_sel  ? spi_data_do  :
                                         spi_stat_sel  ? spi_stat_do  :
                                         spi_rxn_sel   ? spi_rxn_do   :
                                         spi_rxw_sel   ? spi_rxw_do   :
                                         spi_ctrl_sel  ? spi_ctrl_do  : spi_div_do;
    assign s_rdata[S_SPI1*32    +: 32] = spi1_data_sel ? spi1_data_do :
                                         spi1_stat_sel ? spi1_stat_do :
                                         spi1_rxn_sel  ? spi1_rxn_do  :
                                         spi1_rxw_sel  ? spi1_rxw_do  :
                                         spi1_ctrl_sel ? spi1_ctrl_do : spi1_div_do;
    assign s_rdata[S_JA_GPIO*32 +: 32] = ja_gpio_rdata;
    assign s_rdata[S_I2C*32     +: 32] = i2c_data_sel  ? i2c_data_do  : i2c_ctrl_sel  ? i2c_ctrl_do  : i2c_div_do;
    assign s_rdata[S_SPICFG*32  +: 32] = spicfg_do;
    assign s_rdata[S_IPC*32     +: 32] = ipc_rdata;
    assign s_rdata[S_MBOX*32    +: 32] = mbox_rdata;
    assign s_rdata[S_DMA*32     +: 32] = dma_rdata;
    assign s_rdata[S_BOOT*32    +: 32] = boot_a_hi ? boot_entry : {31'b0, boot_flag};

    /* The UART line out: the CPU's UART unless the hardware bootloader is
     * driving it (its own private instance, DIV=48). */
    assign ser_tx = boot_active ? fsm_ser_tx : cpu_ser_tx;

    /* ---------------- read mux / handshake, per tile ---------------- */

    /* The uncore half of each tile's bus mux: tN_ext_ready/tN_ext_rdata go
     * straight back into the tile's own mux and from there to the core's
     * mem_ready/mem_rdata, combinationally, so every wait state -- a
     * slave's own, or a turn waited at its arbiter -- reaches the core
     * unchanged.
     *
     * ready: the tile's slave answered it (tN_ready is already gated by the
     * arbiter's grant, so a tile waiting its turn sees 0), or the address
     * was unmapped. rdata: the hit slave's read data -- all slaves' rdata
     * are broadcast to both tiles, and a tile only samples it on its ready.
     *
     * ext_unmapped must be valid in the cycle ext_ready is, since the tile
     * records a fault on ext_unmapped && mem_ready. Both of its sources
     * are: tN_unmapped is answered at once with ready = 1, and the IPC
     * block's refusal is taken only together with the IPC ready that goes
     * to this tile (tN_ready[S_IPC]), i.e. when its arbiter is serving this
     * tile -- while a tile waits for its turn, ipc_err belongs to the other
     * tile's access and must not leak across. A refused access reads 0 like
     * an unmapped one (rtl/soc/ipc.v drives rdata = 0 when it refuses). */
    integer ri;

    always @* begin
        t0_ext_rdata = 32'h0000_0000;
        t1_ext_rdata = 32'h0000_0000;
        if (t0_rom_dec) t0_ext_rdata = rom_rdata0;
        if (t1_rom_dec) t1_ext_rdata = rom_rdata1;
        for (ri = 0; ri < NS; ri = ri + 1) begin
            if (t0_pass[ri]) t0_ext_rdata = t0_ext_rdata | s_rdata[ri*32 +: 32];
            if (t1_pass[ri]) t1_ext_rdata = t1_ext_rdata | s_rdata[ri*32 +: 32];
        end
    end

    assign t0_ext_ready    = (|t0_ready) || t0_unmapped || t0_rom_ready;
    assign t1_ext_ready    = (|t1_ready) || t1_unmapped || t1_rom_ready;
    assign t0_ext_unmapped = t0_unmapped || (t0_ready[S_IPC] && ipc_err);
    assign t1_ext_unmapped = t1_unmapped || (t1_ready[S_IPC] && ipc_err);

endmodule
