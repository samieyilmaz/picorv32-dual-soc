/* PicoRV32 SoC: CPU + address decode + 32KB BRAM + QSPI flash reader + GPIO + UART.
 *
 * Memory map (CPU addresses):
 *   0x00000000-0x00007FFF  32 KB BRAM        .text/.data/.bss/stack
 *   0x00400000-0x005FFFFF  flash window, RO  -> physical flash 0x200000-0x3FFFFF
 *   0x02000000             LED register      bits [15:0] -> LD0..LD15
 *   0x03000000             UART clock divider
 *   0x03000004             UART data
 *   0x04000000             spimemio config   (quad/DDR/dummy-cycle enable)
 *
 * The flash window is biased by +2MB so the payload sits above the FPGA
 * bitstream while the linker still sees the 0x00400000 origin the spec asks
 * for. See scripts/mcs.tcl -- the two offsets must move together.
 */

module soc (
    input         clk,
    input         resetn,

    output        trap,

    output [15:0] leds,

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

    picorv32 #(
        .PROGADDR_RESET   (32'h0040_0000),  /* reset vector: the flash window */
        .STACKADDR        (32'h0000_8000),  /* top of BRAM; boot.S sets sp too */
        .BARREL_SHIFTER   (1),
        .COMPRESSED_ISA   (0),
        .ENABLE_MUL       (0),
        .ENABLE_DIV       (0),
        .ENABLE_IRQ       (0),
        .ENABLE_COUNTERS  (1),
        .ENABLE_COUNTERS64(0),
        .CATCH_MISALIGN   (1),
        .CATCH_ILLINSN    (1)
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
        .irq       (32'b0)
    );

    wire is_write = |mem_wstrb;

    /* ---------------- address decode ---------------- */

    wire bram_sel     = mem_valid && (mem_addr[31:15] == 17'd0);
    wire flash_sel    = mem_valid && (mem_addr[31:21] == 11'd2);
    wire led_sel      = mem_valid && (mem_addr == 32'h0200_0000);
    wire uart_div_sel = mem_valid && (mem_addr == 32'h0300_0000);
    wire uart_dat_sel = mem_valid && (mem_addr == 32'h0300_0004);
    wire spicfg_sel   = mem_valid && (mem_addr == 32'h0400_0000);

    /* Anything unmapped is still acknowledged. Without this a stray access
     * stalls the core forever and looks identical to a dead clock. */
    wire unmapped_sel = mem_valid && !bram_sel && !flash_sel && !led_sel &&
                        !uart_div_sel && !uart_dat_sel && !spicfg_sel;

    /* ---------------- BRAM ---------------- */

    wire [31:0] bram_rdata;
    reg         bram_ready;

    bram #(.WORDS(8192)) ram (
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

    /* ---------------- QSPI flash (read-only) ---------------- */

    /* Reads go to the controller; writes into the flash window are dropped but
     * still acknowledged, so a stray store cannot hang the core. */
    wire        flash_rd = flash_sel && !is_write;
    wire        flash_ready;
    wire [31:0] flash_rdata;
    wire [31:0] spicfg_do;

    spimemio flash (
        .clk    (clk),
        .resetn (resetn),
        .valid  (flash_rd),
        .ready  (flash_ready),
        /* +2MB bias: CPU 0x00400000 -> physical flash offset 0x00200000 */
        .addr   ({3'b001, mem_addr[20:0]}),
        .rdata  (flash_rdata),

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
