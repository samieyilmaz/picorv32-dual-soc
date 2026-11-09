/* PicoRV32 SoC: CPU + address decode + 64KB BRAM + QSPI flash reader (cached,
 * execute-in-place) + GPIO + UART.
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
 *   0x1FFF0000-0x1FFF1FFF  8 KB boot ROM, RO writes dropped but acked; PROGADDR_RESET
 *                                            = 0x1FFF0000, runs first on every reset;
 *                                            the UART ISP bootloader (rtl/bootrom.v)
 *   0x20000000-0x20000FFF  4 KB BRAM header  .isr_vector (32 words) + .itcm dispatcher,
 *                                            copied from flash at boot;
 *                                            PROGADDR_IRQ = 0x20000080
 *   0x20001000-0x2000FFFF  60 KB BRAM        .data/.bss/stack
 *   0x30000000-0x3000FFFF  64 KB HEAP BRAM   dedicated second rtl/bram.v instance, heap only
 *                                            -- never holds code/.data/.bss/stack, so a
 *                                            runaway heap cannot corrupt them
 *   0x40000000             UART clock divider
 *   0x40000004             UART data
 *   0x40000008             reserved (STATUS) -- deliberately NOT decoded, see below
 *   0x40020000             LED register      bits [15:0] -> LD0..LD15
 *   0x40020400             SWITCH gpio_in    16 slide switches, IRQ 3 (rtl/gpio_in.v)
 *   0x40020800             BUTTON gpio_in    btnU/L/R/D, IRQ 4 (rtl/gpio_in.v)
 *   0x40020C00             SEG7 display      4-digit 7-segment, hex + DP, hardware
 *                                            scan (rtl/seg7.v)
 *   0x40021000             SPI master        DIV/CTRL/DATA, Pmod JA (rtl/spi_master.v)
 *   0x40021400             SPI1 master       DIV/CTRL/DATA, Pmod JB, second instance
 *                                            of the same rtl/spi_master.v block
 *   0x40021800             JA_GPIO           display DC/RST GPIO, Pmod JA (rtl/gpio_out.v)
 *   0x40022000             I2C master        DIV/CTRL/DATA, Pmod JB top row (JB7/JB8),
 *                                            rtl/i2c_master.v
 *   0x40023C00             spimemio config   quad/DDR/dummy-cycle enable -- ours IS the
 *                                            flash controller's config register
 *   0xE000ED00             BUSFAULT          first unmapped bus access, IRQ 5
 *                                            (rtl/busfault.v)
 *
 * The address decode below (in_region() plus the BASE/BITS localparams under
 * "address decode") is the authoritative, synthesised version of this table
 * -- if the two ever disagree, the localparams win. The firmware side of that
 * agreement (fw/sdk/picorv_soc/include/picorv_soc.h) is a hand-copy of these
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
 * no room to grow), while the LED and the gpio_in blocks lived a whole region
 * away. UART now has its own base with room above it. BRAM, flash and the
 * boot ROM stay exact-size decodes (not picosoc's 16MB top-byte windows) so
 * an out-of-bounds access still falls into unmapped_sel instead of aliasing
 * back into real memory.
 *
 * The flash window is biased by +2MB so the payload sits above the FPGA
 * bitstream while the linker still sees the 0x08000000 origin. The bias
 * itself is the FLASH_PHYS_BASE parameter below; every other place that needs
 * to agree with it (the top-level Makefile's FLASH_OFFSET, fw/boot/boot.c,
 * this file's own FLASH_BASE localparam vs. the linker script's FLASH
 * origin) must be kept in sync by hand -- there is no mechanical check for
 * it any more.
 */

module soc #(
    parameter integer GPIO_SAMPLE_CYCLES = 500000, /* 10 ms at 50 MHz; see rtl/gpio_in.v */
    parameter         BOOTROM_INIT       = "",     /* rtl/bootrom.v $readmemh image */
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

    output        trap,

    output [15:0] leds,

    output [ 7:0] seg_n,   /* 7-segment cathodes A..G,DP, active low (rtl/seg7.v) */
    output [ 3:0] an_n,    /* 7-segment digit anodes, active low, bit 0 = rightmost */

    input  [15:0] sw,     /* 16 slide switches, debounced through gpio_in */
    input  [ 3:0] btn,    /* bit 0=U, 1=L, 2=R, 3=D; btnC is the reset, not a GPIO input */

    output        ser_tx,
    input         ser_rx,

    /* SPI master (rtl/spi_master.v), wired out to Pmod JA in board/basys3/top.v.
     * CPOL/CPHA/CS only -- DC/RST are separate GPIO below. */
    output        spi_sck,
    output        spi_mosi,
    input         spi_miso,
    output        spi_cs_n,

    /* SPI master #2 (rtl/spi_master.v), a second independent instance
     * wired out to Pmod JB in board/basys3/top.v -- same register shape as SPI
     * above, just its own DIV/CTRL/DATA block and its own bus. */
    output        spi1_sck,
    output        spi1_mosi,
    input         spi1_miso,
    output        spi1_cs_n,

    /* GPIO output (rtl/gpio_out.v), a 2-bit instance for Pmod JA's
     * display: bit0 DC, bit1 RST -- plain levels, no inversion, unrelated
     * to the SPI protocol above. */
    output        ja_gpio_dc,
    output        ja_gpio_rst,

    /* I2C master (rtl/i2c_master.v), wired out to Pmod JB's top row
     * (JB7/JB8) in board/basys3/top.v -- unrelated to SPI1 above, which sits on
     * JB's bottom row (JB1-4) for the SD card. True open-drain: this
     * module only ever drives a line low or releases it, never drives
     * high, so it exposes a bare oe per line rather than SPI's push-pull
     * signals; i2c_sda_i is the only input (no clock-stretching support,
     * so SCL's own level is never read back). */
    output        i2c_scl_oe,
    output        i2c_sda_oe,
    input         i2c_sda_i,

    /* QSPI flash, split into the three-signal form the pads need */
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

    /* Memory regions. BRAM is rtl/bram.v, the boot ROM is rtl/bootrom.v. */
    localparam [31:0] FLASH_BASE    = 32'h0800_0000;  localparam integer FLASH_BITS    = 21;  /*  2 MB  */
    localparam [31:0] BOOTROM_BASE  = 32'h1FFF_0000;  localparam integer BOOTROM_BITS  = 13;  /*  8 KB  */
    localparam [31:0] BRAM_BASE     = 32'h2000_0000;  localparam integer BRAM_BITS     = 16;  /* 64 KB  */
    localparam [31:0] HEAP_BASE     = 32'h3000_0000;  localparam integer HEAP_BITS     = 16;  /* 64 KB  */

    /* Peripherals. UART is at the peripheral base; the LED and the two
     * gpio_in blocks follow 1 KB apart from 0x4002_0000; SPICFG tops the
     * group. Only DIV (UART_BASE+0x0) and DATA (UART_BASE+0x4)
     * are decoded below; +0x8 is reserved for a future STATUS register and is
     * deliberately left OUT of the decode, so an access there falls through
     * to unmapped_sel/BUSFAULT (IRQ 5) instead of silently reading zero --
     * do not "fix" that by adding a third sel. */
    localparam [31:0] UART_BASE     = 32'h4000_0000;  localparam integer UART_BITS     =  2;  /*  4 B   */
    localparam [31:0] LED_BASE      = 32'h4002_0000;  localparam integer LED_BITS      =  2;  /*  4 B   */
    localparam [31:0] SW_BASE       = 32'h4002_0400;  localparam integer SW_BITS       = 4;  /* 16 B   */
    localparam [31:0] BTN_BASE      = 32'h4002_0800;  localparam integer BTN_BITS      = 4;  /* 16 B   */
    localparam [31:0] SEG7_BASE     = 32'h4002_0C00;  localparam integer SEG7_BITS     = 2;  /*  4 B   */

    /* SPI master (rtl/spi_master.v), Pmod JA. Three individually decoded
     * registers, spaced like UART's DIV/DATA: +0xC is deliberately left
     * without a sel below, reserved for a future STATUS/IRQ register --
     * see the register-map comment in rtl/spi_master.v. */
    localparam [31:0] SPI_BASE      = 32'h4002_1000;
    localparam [31:0] SPI_DIV_BASE  = SPI_BASE + 32'h0;  localparam integer SPI_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI_CTRL_BASE = SPI_BASE + 32'h4;  localparam integer SPI_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI_DATA_BASE = SPI_BASE + 32'h8;  localparam integer SPI_DATA_BITS = 2;  /*  4 B   */

    /* SPI master #2 (rtl/spi_master.v), Pmod JB. One slot up from SPI
     * above, same DIV/CTRL/DATA layout and the same deliberately-undecoded
     * +0xC. */
    localparam [31:0] SPI1_BASE      = 32'h4002_1400;
    localparam [31:0] SPI1_DIV_BASE  = SPI1_BASE + 32'h0;  localparam integer SPI1_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] SPI1_CTRL_BASE = SPI1_BASE + 32'h4;  localparam integer SPI1_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] SPI1_DATA_BASE = SPI1_BASE + 32'h8;  localparam integer SPI1_DATA_BITS = 2;  /*  4 B   */

    /* GPIO output (rtl/gpio_out.v), a display's DC/RST control pins on
     * Pmod JA, unrelated to the SPI protocol itself -- see the file header
     * comment on rtl/gpio_out.v for why these are not part of SPI's CTRL
     * register. */
    localparam [31:0] JA_GPIO_BASE  = 32'h4002_1800;  localparam integer JA_GPIO_BITS  = 2;  /*  4 B   */

    /* I2C master (rtl/i2c_master.v), Pmod JB top row (JB7/JB8). Same
     * three-individually-decoded-register shape as SPI/SPI1 above, and
     * the same deliberately-undecoded +0xC -- see the register-map
     * comment in rtl/i2c_master.v. */
    localparam [31:0] I2C_BASE      = 32'h4002_2000;
    localparam [31:0] I2C_DIV_BASE  = I2C_BASE + 32'h0;  localparam integer I2C_DIV_BITS  = 2;  /*  4 B   */
    localparam [31:0] I2C_CTRL_BASE = I2C_BASE + 32'h4;  localparam integer I2C_CTRL_BITS = 2;  /*  4 B   */
    localparam [31:0] I2C_DATA_BASE = I2C_BASE + 32'h8;  localparam integer I2C_DATA_BITS = 2;  /*  4 B   */

    localparam [31:0] SPICFG_BASE   = 32'h4002_3C00;  localparam integer SPICFG_BITS   = 2;  /*  4 B   */

    localparam [31:0] BUSFAULT_BASE = 32'hE000_ED00;  localparam integer BUSFAULT_BITS =  4;  /* 16 B   */

    /* ---------------- CPU ---------------- */

    /* The three addresses the core boots/vectors/stacks from, named once so
     * the picorv32 instantiation below and the elaboration guards further
     * down cannot drift apart: both read these, so an edit to one is either
     * mirrored or caught. */
    localparam [31:0] PROGADDR_RESET_L = 32'h1FFF_0000;
    localparam [31:0] PROGADDR_IRQ_L   = 32'h2000_0080;
    localparam [31:0] STACKADDR_L      = 32'h2001_0000;

    wire        mem_valid;
    wire        mem_instr;
    reg         mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [ 3:0] mem_wstrb;
    reg  [31:0] mem_rdata;

    /* Bits [2:0] are core-internal (timer / fault / bus error) and are never
     * driven here. Bit 3 is SWITCH's irq (|PEND), bit 4 is BUTTON's, bit 5 is
     * BUSFAULT's (rtl/busfault.v: |PEND there too); all three are levels
     * that a PEND write clears, never one-cycle pulses -- see the note on
     * lost events in the dispatcher. Bits [31:6] are still tied off, the
     * hook for future peripheral sources. */
    wire        sw_irq, btn_irq, busfault_irq;
    wire [31:0] cpu_irq = {26'b0, busfault_irq, btn_irq, sw_irq, 3'b0};

    picorv32 #(
        .PROGADDR_RESET   (PROGADDR_RESET_L),  /* boot ROM; the bootloader jumps to the app's .boot at 0x0800_1000 */
        .PROGADDR_IRQ     (PROGADDR_IRQ_L),    /* .itcm in BRAM; must match fw/sdk/picorv_soc/linker/picorv_soc.ld */
        .STACKADDR        (STACKADDR_L),       /* top of BRAM; Reset_Handler sets sp too */
        .BARREL_SHIFTER   (1),
        .COMPRESSED_ISA   (0),
        /* Partial-product multiplier; Vivado will likely map this to DSP48
         * slices -- first DSP usage in this design, previously always 0.
         * ENABLE_MUL is left off: picorv32.v's mul generate block checks
         * ENABLE_FAST_MUL first (picorv32.v:272-306), so ENABLE_MUL would
         * never be evaluated here anyway. */
        .ENABLE_FAST_MUL  (1),
        .ENABLE_DIV       (1),  /* serial divider, no DSP cost */
        .ENABLE_IRQ       (1),  /* vectored IRQ support */
        .ENABLE_IRQ_QREGS (1),  /* q0/q1 instead of clobbering gp/tp */
        .ENABLE_IRQ_TIMER (1),  /* free cycle-countdown timer on IRQ 0 */
        .ENABLE_COUNTERS  (1),
        .ENABLE_COUNTERS64(0),
        .CATCH_MISALIGN   (1),  /* with ENABLE_IRQ: misalign faults as IRQ 2 */
        .CATCH_ILLINSN    (1),  /* with ENABLE_IRQ: illegal insn faults as IRQ 1 */
        /* Bits 0-2 (timer/ebreak/buserror) are one-cycle events and must stay
         * latched (the default). Bits 3-31 are external IRQ lines and are
         * level-sensitive (SWITCH/BUTTON's irq = |PEND): with the default
         * all-ones latching, the core ORs the still-high line back into
         * irq_pending on the very cycle it enters the handler (picorv32.v
         * :1512-1516,:1915-1920), before the handler has cleared PEND, so
         * after retirq it dispatches once more for a source the handler
         * already serviced -- one spurious interrupt per event. Unlatching
         * bits 3-31 makes irq_pending track the live level instead, so it
         * drops out on its own once PEND is cleared. */
        .LATCHED_IRQ      (32'h0000_0007)
    ) cpu (
        .clk       (clk),
        .resetn    (resetn),
        .trap      (trap),
        .mem_valid (mem_valid),
        .mem_instr (mem_instr),
        .mem_ready (mem_ready),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb),
        .mem_rdata (mem_rdata),
        .irq       (cpu_irq)
    );

    wire is_write = |mem_wstrb;

    /* ---------------- address decode ---------------- */

    wire bram_sel     = mem_valid && in_region(mem_addr, BRAM_BASE,     BRAM_BITS);
    wire heap_sel     = mem_valid && in_region(mem_addr, HEAP_BASE,     HEAP_BITS);
    wire bootrom_sel  = mem_valid && in_region(mem_addr, BOOTROM_BASE,  BOOTROM_BITS);
    wire flash_sel    = mem_valid && in_region(mem_addr, FLASH_BASE,    FLASH_BITS);
    wire spicfg_sel   = mem_valid && in_region(mem_addr, SPICFG_BASE,   SPICFG_BITS);
    /* UART_BASE + 0x8 (STATUS) is intentionally not given a sel here -- see
     * the comment on UART_BASE above. It falls through to unmapped_sel. */
    wire uart_div_sel = mem_valid && in_region(mem_addr, UART_BASE + 32'h0, UART_BITS);
    wire uart_dat_sel = mem_valid && in_region(mem_addr, UART_BASE + 32'h4, UART_BITS);
    wire led_sel      = mem_valid && in_region(mem_addr, LED_BASE,      LED_BITS);
    wire sw_sel       = mem_valid && in_region(mem_addr, SW_BASE,       SW_BITS);
    wire btn_sel      = mem_valid && in_region(mem_addr, BTN_BASE,      BTN_BITS);
    wire seg7_sel     = mem_valid && in_region(mem_addr, SEG7_BASE,     SEG7_BITS);
    /* SPI_BASE + 0xC (a future STATUS/IRQ register) is intentionally not
     * given a sel here -- see the comment on SPI_BASE above. */
    wire spi_div_sel  = mem_valid && in_region(mem_addr, SPI_DIV_BASE,  SPI_DIV_BITS);
    wire spi_ctrl_sel = mem_valid && in_region(mem_addr, SPI_CTRL_BASE, SPI_CTRL_BITS);
    wire spi_data_sel = mem_valid && in_region(mem_addr, SPI_DATA_BASE, SPI_DATA_BITS);
    /* SPI1_BASE + 0xC is likewise left undecoded -- see SPI1_BASE above. */
    wire spi1_div_sel  = mem_valid && in_region(mem_addr, SPI1_DIV_BASE,  SPI1_DIV_BITS);
    wire spi1_ctrl_sel = mem_valid && in_region(mem_addr, SPI1_CTRL_BASE, SPI1_CTRL_BITS);
    wire spi1_data_sel = mem_valid && in_region(mem_addr, SPI1_DATA_BASE, SPI1_DATA_BITS);
    wire ja_gpio_sel   = mem_valid && in_region(mem_addr, JA_GPIO_BASE,   JA_GPIO_BITS);
    /* I2C_BASE + 0xC is likewise left undecoded -- see I2C_BASE above. */
    wire i2c_div_sel   = mem_valid && in_region(mem_addr, I2C_DIV_BASE,   I2C_DIV_BITS);
    wire i2c_ctrl_sel  = mem_valid && in_region(mem_addr, I2C_CTRL_BASE,  I2C_CTRL_BITS);
    wire i2c_data_sel  = mem_valid && in_region(mem_addr, I2C_DATA_BASE,  I2C_DATA_BITS);
    wire busfault_sel = mem_valid && in_region(mem_addr, BUSFAULT_BASE, BUSFAULT_BITS);

    /* Anything unmapped is still acknowledged. Without this a stray access
     * stalls the core forever and looks identical to a dead clock.
     *
     * busfault_sel MUST be in this exclusion list: without it, reading the
     * fault recorder's own registers would itself fault. */
    wire unmapped_sel = mem_valid && !bram_sel && !heap_sel && !bootrom_sel && !flash_sel &&
                        !led_sel && !uart_div_sel && !uart_dat_sel &&
                        !spicfg_sel && !sw_sel && !btn_sel && !busfault_sel &&
                        !seg7_sel && !spi_div_sel && !spi_ctrl_sel && !spi_data_sel &&
                        !spi1_div_sel && !spi1_ctrl_sel && !spi1_data_sel &&
                        !ja_gpio_sel && !i2c_div_sel && !i2c_ctrl_sel && !i2c_data_sel;

    /* ---------------- BRAM ---------------- */

    wire [31:0] bram_rdata;
    reg         bram_ready;

    bram #(.WORDS(16384)) ram (
        .clk   (clk),
        .sel   (bram_sel),
        .addr  (mem_addr),
        .wdata (mem_wdata),
        .wstrb (mem_wstrb),
        .rdata (bram_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) bram_ready <= 1'b0;
        else         bram_ready <= bram_sel && !bram_ready;
    end

    /* ---------------- heap BRAM ---------------- */

    /* A second, independent rtl/bram.v instance dedicated to the heap
     * (fw/sdk/picorv_soc/linker/picorv_soc.ld: HEAP region, _heap_start/
     * _heap_end). Deliberately its own BRAM rather than space carved out of
     * the main one above: a runaway allocator can only run into its own
     * region's unmapped_sel/BUSFAULT, never into .data/.bss/stack. */
    wire [31:0] heap_rdata;
    reg         heap_ready;

    bram #(.WORDS(16384)) heap_ram (
        .clk   (clk),
        .sel   (heap_sel),
        .addr  (mem_addr),
        .wdata (mem_wdata),
        .wstrb (mem_wstrb),
        .rdata (heap_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) heap_ready <= 1'b0;
        else         heap_ready <= heap_sel && !heap_ready;
    end

    /* ---------------- boot ROM ---------------- */

    /* Read-only: writes into the boot ROM window are dropped but still
     * acknowledged immediately in the read mux below, mirroring the flash
     * window. Only reads use the registered ready. */
    wire [31:0] bootrom_rdata;
    reg         bootrom_ready;

    bootrom #(.BOOTROM_INIT(BOOTROM_INIT)) brom (
        .clk   (clk),
        .sel   (bootrom_sel),
        .addr  (mem_addr),
        .rdata (bootrom_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) bootrom_ready <= 1'b0;
        else         bootrom_ready <= bootrom_sel && !is_write && !bootrom_ready;
    end

    /* ---------------- QSPI flash (read-only, cached) ---------------- */

    /* Reads go to the cache, which fetches from the controller on a miss;
     * writes into the flash window are dropped but still acknowledged, so a
     * stray store cannot hang the core. The cache never sees writes. */
    wire        flash_rd = flash_sel && !is_write;
    wire        flash_ready;
    wire [31:0] flash_rdata;
    wire [31:0] spicfg_do;

    wire        fc_sp_valid;
    wire        fc_sp_ready;
    wire [20:0] fc_sp_addr;
    wire [31:0] fc_sp_rdata;

    flash_cache fcache (
        .clk     (clk),
        .resetn  (resetn),

        .valid   (flash_rd),
        .ready   (flash_ready),
        .addr    (mem_addr[20:0]),
        .rdata   (flash_rdata),

        .sp_valid (fc_sp_valid),
        .sp_ready (fc_sp_ready),
        .sp_addr  (fc_sp_addr),
        .sp_rdata (fc_sp_rdata)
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

    /* The three picorv32 parameters above are addresses INTO the regions in
     * the decode table, so an edit to one that is not mirrored in the other
     * is the failure this design cannot survive: the core would reset, vector
     * or stack into the unmapped catch-all and read zeros forever.
     * picorv_soc.ld asserts its own layout, but nothing on the firmware side
     * ties PROGADDR_RESET/PROGADDR_IRQ to the bootloader/app ELFs any more
     * (that used to be a mechanical check-irq target); this elaboration-time
     * guard is what still ties them to the regions here. Elaborated once,
     * alongside the flash guards above. */
    initial begin
        if (!in_region(PROGADDR_RESET_L, BOOTROM_BASE, BOOTROM_BITS))
            $error("soc: PROGADDR_RESET (0x%08h) is outside the boot ROM region (0x%08h, %0d bits)",
                   PROGADDR_RESET_L, BOOTROM_BASE, BOOTROM_BITS);
        if (!in_region(PROGADDR_IRQ_L, BRAM_BASE, BRAM_BITS))
            $error("soc: PROGADDR_IRQ (0x%08h) is outside the BRAM region (0x%08h, %0d bits)",
                   PROGADDR_IRQ_L, BRAM_BASE, BRAM_BITS);
        if (STACKADDR_L != BRAM_BASE + (32'h1 << BRAM_BITS))
            $error("soc: STACKADDR (0x%08h) is not the top of the BRAM region (0x%08h)",
                   STACKADDR_L, BRAM_BASE + (32'h1 << BRAM_BITS));
    end

    spimemio flash (
        .clk    (clk),
        .resetn (resetn),
        .valid  (fc_sp_valid),
        .ready  (fc_sp_ready),
        /* Physical flash address = FLASH_PHYS_BASE + the CPU-relative
         * flash-window offset. FLASH_PHYS_BASE is 2MB-aligned (guarded
         * above) and fc_sp_addr is always < 2MB, so a bitwise OR would give
         * the identical result here -- "+" is used because it reads as
         * "base plus offset" without asking the reader to first confirm the
         * two operands' bit ranges never overlap. */
        .addr   (FLASH_PHYS_BASE[23:0] + {3'b000, fc_sp_addr}),
        .rdata  (fc_sp_rdata),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (flash_io0_oe), .flash_io1_oe (flash_io1_oe),
        .flash_io2_oe (flash_io2_oe), .flash_io3_oe (flash_io3_oe),
        .flash_io0_do (flash_io0_do), .flash_io1_do (flash_io1_do),
        .flash_io2_do (flash_io2_do), .flash_io3_do (flash_io3_do),
        .flash_io0_di (flash_io0_di), .flash_io1_di (flash_io1_di),
        .flash_io2_di (flash_io2_di), .flash_io3_di (flash_io3_di),

        .cfgreg_we (spicfg_sel && is_write ? mem_wstrb : 4'b0000),
        .cfgreg_di (mem_wdata),
        .cfgreg_do (spicfg_do)
    );

    /* ---------------- LEDs ---------------- */

    /* rtl/gpio_out.v, WIDTH=16 -- the same generic output-register block
     * JA_GPIO uses, just wired to LD0..LD15 instead of a display's DC/RST
     * pins. GPIO_TypeDef (picorv_soc.h) already covered LED and JA_GPIO
     * with one struct; this gives them one hardware block too, rather than
     * LED alone keeping a hand-rolled register. */
    wire [31:0] led_rdata;

    gpio_out #(.WIDTH(16)) led (
        .clk    (clk),
        .resetn (resetn),
        .sel    (led_sel),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (led_rdata),
        .pins   (leds)
    );

    /* ---------------- switches / buttons (gpio_in) ---------------- */

    wire [31:0] sw_rdata, btn_rdata;

    gpio_in #(
        .WIDTH        (16),
        .SAMPLE_CYCLES(GPIO_SAMPLE_CYCLES)
    ) switches (
        .clk    (clk),
        .resetn (resetn),
        .pins   (sw),
        .sel    (sw_sel),
        .addr   (mem_addr[3:0]),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (sw_rdata),
        .irq    (sw_irq)
    );

    gpio_in #(
        .WIDTH        (4),
        .SAMPLE_CYCLES(GPIO_SAMPLE_CYCLES)
    ) buttons (
        .clk    (clk),
        .resetn (resetn),
        .pins   (btn),
        .sel    (btn_sel),
        .addr   (mem_addr[3:0]),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (btn_rdata),
        .irq    (btn_irq)
    );

    /* ---------------- 7-segment display ---------------- */

    /* One RW register (DATA: [15:0] hex digits, [19:16] decimal points);
     * the scan, decode and multiplexing all live in rtl/seg7.v, driven by
     * the default SCAN_CYCLES (1 ms per digit at 50 MHz). */
    wire [31:0] seg7_rdata;

    seg7 seg7_i (
        .clk    (clk),
        .resetn (resetn),
        .sel    (seg7_sel),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (seg7_rdata),

        .seg_n (seg_n),
        .an_n  (an_n)
    );

    /* ---------------- SPI master (Pmod JA) ---------------- */

    /* Three independently-decoded registers, same reg_*_we/di/do shape as
     * simpleuart below -- see rtl/spi_master.v for why that (rather than
     * gpio_in.v's single sel+addr) is what lets SPI_BASE+0xC stay
     * genuinely undecoded. reg_data_wait blocks mem_ready for the DATA
     * write's whole 8-bit transfer, exactly like uart_dat_wait does for
     * UART's DATA. */
    wire [31:0] spi_div_do;
    wire [31:0] spi_ctrl_do;
    wire [31:0] spi_data_do;
    wire        spi_data_wait;

    spi_master spi (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (spi_div_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_div_di (mem_wdata),
        .reg_div_do (spi_div_do),

        .reg_ctrl_we (spi_ctrl_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_ctrl_di (mem_wdata),
        .reg_ctrl_do (spi_ctrl_do),

        .reg_data_we   (spi_data_sel && is_write),
        .reg_data_di   (mem_wdata),
        .reg_data_do   (spi_data_do),
        .reg_data_wait (spi_data_wait),

        .spi_sck  (spi_sck),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .spi_cs_n (spi_cs_n)
    );

    /* ---------------- SPI master #2 (Pmod JB) ---------------- */

    /* Second, independent instance of the same rtl/spi_master.v block as
     * above, decoded at SPI1_BASE and wired out to Pmod JB in board/basys3/top.v --
     * its own bus, own shift engine, own CS bit. */
    wire [31:0] spi1_div_do;
    wire [31:0] spi1_ctrl_do;
    wire [31:0] spi1_data_do;
    wire        spi1_data_wait;

    spi_master spi1 (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (spi1_div_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_div_di (mem_wdata),
        .reg_div_do (spi1_div_do),

        .reg_ctrl_we (spi1_ctrl_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_ctrl_di (mem_wdata),
        .reg_ctrl_do (spi1_ctrl_do),

        .reg_data_we   (spi1_data_sel && is_write),
        .reg_data_di   (mem_wdata),
        .reg_data_do   (spi1_data_do),
        .reg_data_wait (spi1_data_wait),

        .spi_sck  (spi1_sck),
        .spi_mosi (spi1_mosi),
        .spi_miso (spi1_miso),
        .spi_cs_n (spi1_cs_n)
    );

    /* ---------------- display GPIO (Pmod JA) ---------------- */

    /* rtl/gpio_out.v, a 2-bit instance for Pmod JA: bit0 DC, bit1 RST for
     * an attached display (e.g. ST7789) -- see the file header comment on
     * rtl/gpio_out.v for why these moved out of spi_master.v's CTRL
     * register. */
    wire [31:0] ja_gpio_rdata;

    gpio_out #(.WIDTH(2)) ja_gpio (
        .clk    (clk),
        .resetn (resetn),
        .sel    (ja_gpio_sel),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (ja_gpio_rdata),
        .pins   ({ja_gpio_rst, ja_gpio_dc})
    );

    /* ---------------- I2C master (Pmod JB top row) ---------------- */

    /* rtl/i2c_master.v -- three independently-decoded registers, same
     * reg_*_we/di/do shape as SPI above, plus a DATA-style blocking
     * contract on BOTH the CTRL (START/STOP pulses) and DATA (byte
     * write/read) registers -- see rtl/i2c_master.v's header comment. */
    wire [31:0] i2c_div_do;
    wire [31:0] i2c_ctrl_do;
    wire        i2c_ctrl_wait;
    wire [31:0] i2c_data_do;
    wire        i2c_data_wait;

    i2c_master i2c (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (i2c_div_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_div_di (mem_wdata),
        .reg_div_do (i2c_div_do),

        .reg_ctrl_we   (i2c_ctrl_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_ctrl_di   (mem_wdata),
        .reg_ctrl_do   (i2c_ctrl_do),
        .reg_ctrl_wait (i2c_ctrl_wait),

        .reg_data_we   (i2c_data_sel && is_write),
        .reg_data_re   (i2c_data_sel && !is_write),
        .reg_data_di   (mem_wdata),
        .reg_data_do   (i2c_data_do),
        .reg_data_wait (i2c_data_wait),

        .i2c_scl_oe (i2c_scl_oe),
        .i2c_sda_oe (i2c_sda_oe),
        .i2c_sda_i  (i2c_sda_i)
    );

    /* ---------------- bus fault recorder ---------------- */

    /* The strobe busfault.v latches on. Qualified with the SoC's own
     * mem_ready -- combinational, from the case statement below, despite
     * being declared `reg` -- rather than the raw unmapped_sel decode, so it
     * fires on the cycle the faulting transfer actually retires: the general
     * condition for "this transaction is done" on this bus is mem_valid &&
     * mem_ready, and that is exactly what this is (unmapped_sel already
     * implies mem_valid).
     *
     * On the unmapped path mem_ready is a constant 1, so today this reduces
     * to unmapped_sel itself; the qualification is kept because it is the
     * condition that stays correct if that path ever gains a wait state.
     *
     * Why that is exactly one cycle, not "probably" one cycle: picorv32's
     * mem_valid is a registered output (rtl/vendor/picorv32.v, `output reg
     * mem_valid`), set going into a transfer and cleared synchronously the
     * cycle mem_xfer = mem_valid && mem_ready is observed true
     * (picorv32.v:570,607,625) -- never combinationally, never held an
     * extra cycle "just in case". mem_addr is likewise only updated at the
     * start of a transfer (mem_la_read/mem_la_write), so it cannot change
     * out from under an outstanding one. Since unmapped_sel's mem_ready is
     * itself pure combinational function of mem_valid and the (stable-for-
     * the-transfer) address decode, mem_valid && mem_ready for THIS
     * transaction can be true for one cycle at most: the very cycle it
     * first goes true, mem_valid is scheduled to drop on the next posedge.
     * There is no wait state here for the core to sit in a second time.
     * sim/tb_busfault.v proves the consequence directly: a single faulting
     * access leaves PEND[1] (overflow) clear. */
    wire fault_strobe = unmapped_sel && mem_ready;
    wire [31:0] busfault_rdata;

    busfault faultrec (
        .clk            (clk),
        .resetn         (resetn),

        .fault          (fault_strobe),
        .fault_addr     (mem_addr),
        .fault_is_write (is_write),
        .fault_is_instr (mem_instr),

        .sel    (busfault_sel),
        .addr   (mem_addr[3:0]),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (busfault_rdata),
        .irq    (busfault_irq)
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

    simpleuart uart (
        .clk    (clk),
        .resetn (resetn),
        .ser_tx (ser_tx),
        .ser_rx (ser_rx),

        .reg_div_we (uart_div_sel && is_write ? mem_wstrb : 4'b0000),
        .reg_div_di (mem_wdata),
        .reg_div_do (uart_div_do),

        .reg_dat_we   (uart_dat_sel && is_write),
        .reg_dat_re   (uart_dat_sel && !is_write),
        .reg_dat_di   (mem_wdata),
        .reg_dat_do   (uart_dat_do),
        .reg_dat_wait (uart_dat_wait)
    );

    /* ---------------- read mux / handshake ---------------- */

    always @* begin
        mem_ready = 1'b0;
        mem_rdata = 32'h0000_0000;

        case (1'b1)
            bram_ready: begin
                mem_ready = 1'b1;
                mem_rdata = bram_rdata;
            end
            heap_ready: begin
                mem_ready = 1'b1;
                mem_rdata = heap_rdata;
            end
            bootrom_sel: begin
                /* writes are acked immediately, reads wait on the registered port */
                mem_ready = is_write ? 1'b1 : bootrom_ready;
                mem_rdata = bootrom_rdata;
            end
            flash_sel: begin
                /* writes are acked immediately, reads wait on the controller */
                mem_ready = is_write ? 1'b1 : flash_ready;
                mem_rdata = flash_rdata;
            end
            led_sel: begin
                mem_ready = 1'b1;
                mem_rdata = led_rdata;
            end
            sw_sel: begin
                mem_ready = 1'b1;
                mem_rdata = sw_rdata;
            end
            btn_sel: begin
                mem_ready = 1'b1;
                mem_rdata = btn_rdata;
            end
            seg7_sel: begin
                mem_ready = 1'b1;
                mem_rdata = seg7_rdata;
            end
            busfault_sel: begin
                mem_ready = 1'b1;
                mem_rdata = busfault_rdata;
            end
            uart_div_sel: begin
                mem_ready = 1'b1;
                mem_rdata = uart_div_do;
            end
            uart_dat_sel: begin
                mem_ready = !uart_dat_wait;
                mem_rdata = uart_dat_do;
            end
            spicfg_sel: begin
                mem_ready = 1'b1;
                mem_rdata = spicfg_do;
            end
            spi_div_sel: begin
                mem_ready = 1'b1;
                mem_rdata = spi_div_do;
            end
            spi_ctrl_sel: begin
                mem_ready = 1'b1;
                mem_rdata = spi_ctrl_do;
            end
            spi_data_sel: begin
                mem_ready = !spi_data_wait;
                mem_rdata = spi_data_do;
            end
            spi1_div_sel: begin
                mem_ready = 1'b1;
                mem_rdata = spi1_div_do;
            end
            spi1_ctrl_sel: begin
                mem_ready = 1'b1;
                mem_rdata = spi1_ctrl_do;
            end
            spi1_data_sel: begin
                mem_ready = !spi1_data_wait;
                mem_rdata = spi1_data_do;
            end
            ja_gpio_sel: begin
                mem_ready = 1'b1;
                mem_rdata = ja_gpio_rdata;
            end
            i2c_div_sel: begin
                mem_ready = 1'b1;
                mem_rdata = i2c_div_do;
            end
            i2c_ctrl_sel: begin
                mem_ready = !i2c_ctrl_wait;
                mem_rdata = i2c_ctrl_do;
            end
            i2c_data_sel: begin
                mem_ready = !i2c_data_wait;
                mem_rdata = i2c_data_do;
            end
            unmapped_sel: begin
                mem_ready = 1'b1;
                mem_rdata = 32'h0000_0000;
            end
            default: ;
        endcase
    end

endmodule
