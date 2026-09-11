/* PicoRV32 SoC: CPU + address decode + 64KB BRAM + QSPI flash reader (cached,
 * execute-in-place) + GPIO + UART.
 *
 * Memory map (CPU addresses):
 *   0x00000000-0x00000FFF  4 KB BRAM header  .isr_vector (32 words) + .itcm dispatcher,
 *                                            copied from flash at boot; PROGADDR_IRQ = 0x80
 *   0x00001000-0x0000FFFF  60 KB BRAM        .data/.bss/stack
 *   0x00400000-0x005FFFFF  flash window, RO  -> physical flash 0x200000-0x3FFFFF
 *   0x02000000             spimemio config   (quad/DDR/dummy-cycle enable)
 *   0x02000004             UART clock divider
 *   0x02000008             UART data
 *   0x03000000             LED register      bits [15:0] -> LD0..LD15
 *   0x03000010             SWITCH gpio_in    16 slide switches, IRQ 3 (rtl/gpio_in.v)
 *   0x03000020             BUTTON gpio_in    btnU/L/R/D, IRQ 4 (rtl/gpio_in.v)
 *
 * The flash window is read through flash_cache, a read-only cache that sits
 * in front of spimemio -- .text/.rodata execute in place straight out of
 * flash forever, they are never copied into BRAM.
 *
 * spimemio/UART are grouped like the upstream picosoc reference map;
 * LED sits at picosoc's "user peripherals" base since picosoc's own map has
 * no LED register. BRAM/flash stay exact-size decodes (not picosoc's 16MB
 * top-byte windows) so an out-of-bounds access still falls into
 * unmapped_sel instead of aliasing back into real memory.
 *
 * The flash window is biased by +2MB so the payload sits above the FPGA
 * bitstream while the linker still sees the 0x00400000 origin the spec asks
 * for. See scripts/mcs.tcl -- the two offsets must move together.
 */

module soc #(
    parameter integer GPIO_SAMPLE_CYCLES = 500000  /* 10 ms at 50 MHz; see rtl/gpio_in.v */
) (
    input         clk,
    input         resetn,

    output        trap,

    output [15:0] leds,

    input  [15:0] sw,     /* 16 slide switches, debounced through gpio_in */
    input  [ 3:0] btn,    /* bit 0=U, 1=L, 2=R, 3=D; btnC is the reset, not a GPIO input */

    output        ser_tx,
    input         ser_rx,

    /* QSPI flash, split into the three-signal form the pads need */
    output        flash_csb,
    output        flash_clk,
    output        flash_io0_oe, flash_io1_oe, flash_io2_oe, flash_io3_oe,
    output        flash_io0_do, flash_io1_do, flash_io2_do, flash_io3_do,
    input         flash_io0_di, flash_io1_di, flash_io2_di, flash_io3_di
);

    /* ---------------- CPU ---------------- */

    wire        mem_valid;
    wire        mem_instr;
    reg         mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [ 3:0] mem_wstrb;
    reg  [31:0] mem_rdata;

    /* Bits [2:0] are core-internal (timer / fault / bus error) and are never
     * driven here. Bit 3 is SWITCH's irq (|PEND), bit 4 is BUTTON's; both are
     * levels that a PEND write clears, never one-cycle pulses -- see the note
     * on lost events in the dispatcher. Bits [31:5] are still tied off, the
     * hook for future peripheral sources. */
    wire        sw_irq, btn_irq;
    wire [31:0] cpu_irq = {27'b0, btn_irq, sw_irq, 3'b0};

    picorv32 #(
        .PROGADDR_RESET   (32'h0040_1000),  /* .boot; must match fw/device/picorv_soc/linker/picorv_soc.ld */
        .PROGADDR_IRQ     (32'h0000_0080),  /* .itcm in BRAM; must match fw/device/picorv_soc/linker/picorv_soc.ld */
        .STACKADDR        (32'h0001_0000),  /* top of BRAM; Reset_Handler sets sp too */
        .BARREL_SHIFTER   (1),
        .COMPRESSED_ISA   (0),
        .ENABLE_MUL       (0),
        .ENABLE_DIV       (0),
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

    wire bram_sel     = mem_valid && (mem_addr[31:16] == 16'd0);
    wire flash_sel    = mem_valid && (mem_addr[31:21] == 11'd2);
    wire spicfg_sel   = mem_valid && (mem_addr == 32'h0200_0000);
    wire uart_div_sel = mem_valid && (mem_addr == 32'h0200_0004);
    wire uart_dat_sel = mem_valid && (mem_addr == 32'h0200_0008);
    wire led_sel      = mem_valid && (mem_addr == 32'h0300_0000);
    wire sw_sel       = mem_valid && (mem_addr[31:4] == 28'h0300001);
    wire btn_sel      = mem_valid && (mem_addr[31:4] == 28'h0300002);

    /* Anything unmapped is still acknowledged. Without this a stray access
     * stalls the core forever and looks identical to a dead clock. */
    wire unmapped_sel = mem_valid && !bram_sel && !flash_sel && !led_sel &&
                        !uart_div_sel && !uart_dat_sel && !spicfg_sel &&
                        !sw_sel && !btn_sel;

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

    spimemio flash (
        .clk    (clk),
        .resetn (resetn),
        .valid  (fc_sp_valid),
        .ready  (fc_sp_ready),
        /* +2MB bias: CPU 0x00400000 -> physical flash offset 0x00200000 */
        .addr   ({3'b001, fc_sp_addr}),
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

    reg [15:0] led_reg;

    always @(posedge clk) begin
        if (!resetn) begin
            led_reg <= 16'b0;
        end else if (led_sel && is_write) begin
            if (mem_wstrb[0]) led_reg[ 7:0] <= mem_wdata[ 7:0];
            if (mem_wstrb[1]) led_reg[15:8] <= mem_wdata[15:8];
        end
    end

    assign leds = led_reg;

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

    /* ---------------- UART ---------------- */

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
            flash_sel: begin
                /* writes are acked immediately, reads wait on the controller */
                mem_ready = is_write ? 1'b1 : flash_ready;
                mem_rdata = flash_rdata;
            end
            led_sel: begin
                mem_ready = 1'b1;
                mem_rdata = {16'b0, led_reg};
            end
            sw_sel: begin
                mem_ready = 1'b1;
                mem_rdata = sw_rdata;
            end
            btn_sel: begin
                mem_ready = 1'b1;
                mem_rdata = btn_rdata;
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
            unmapped_sel: begin
                mem_ready = 1'b1;
                mem_rdata = 32'h0000_0000;
            end
            default: ;
        endcase
    end

endmodule
