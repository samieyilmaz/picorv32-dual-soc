/* Runs one benchmark image (fw/bench) on the whole PicoRV32 SoC from the flash
 * model and prints what it sends to the UART, up to the EOT byte that ends its
 * output: make simbench. The image is built with a fast UART divider; nothing
 * is printed while a benchmark's clock runs. */

`timescale 1ns / 1ps

module tb_bench #(parameter BOOTROM_INIT = "");
    localparam integer BIT = 8 * 20;             /* UART_DIV_VAL 6: 8 clocks a bit */

    reg clk = 0, resetn = 0;
    always #10 clk = ~clk;                       /* 50 MHz */

    wire tx, csb, sck;
    wire [3:0] oe, dout, dq;
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : pads
        assign dq[g] = oe[g] ? dout[g] : 1'bz;
    end endgenerate
    spiflash_rw flash (.csb (csb), .clk (sck),
                       .io0 (dq[0]), .io1 (dq[1]), .io2 (dq[2]), .io3 (dq[3]));

    wire trap;
    soc #(.BOOTROM_INIT (BOOTROM_INIT), .BOOT_WINDOW_CYCLES (200)) dut (
        .clk (clk), .resetn (resetn), .trap (trap), .leds (), .seg_n (), .an_n (),
        .sw (16'b0), .btn (4'b0), .ser_tx (tx), .ser_rx (1'b1),
        .spi_sck (), .spi_mosi (), .spi_miso (1'b0), .spi_cs_n (),
        .spi1_sck (), .spi1_mosi (), .spi1_miso (1'b1), .spi1_cs_n (),
        .ja_gpio_dc (), .ja_gpio_rst (), .i2c_scl_oe (), .i2c_sda_oe (), .i2c_sda_i (1'b1),
        .flash_csb (csb), .flash_clk (sck),
        .flash_io0_oe (oe[0]), .flash_io1_oe (oe[1]), .flash_io2_oe (oe[2]), .flash_io3_oe (oe[3]),
        .flash_io0_do (dout[0]), .flash_io1_do (dout[1]), .flash_io2_do (dout[2]), .flash_io3_do (dout[3]),
        .flash_io0_di (dq[0]), .flash_io1_di (dq[1]), .flash_io2_di (dq[2]), .flash_io3_di (dq[3])
    );

    string app;
    initial begin
        if (!$value$plusargs("APP=%s", app)) $fatal(1, "+APP=<hex image> is required");
        #1 $readmemh(app, flash.memory);
        #200 resetn = 1;
        #(64'd4_000_000_000) $display("TIMEOUT"); $fatal;
    end

    integer i;
    reg [7:0] c;
    initial forever begin
        @(negedge tx);
        #(BIT + BIT/2);
        for (i = 0; i < 8; i = i + 1) begin c[i] = tx; #BIT; end
        if (c == 4) $finish;
        if (c >= 32 || c == 10) $write("%c", c);
    end

    always @(posedge clk) if (resetn && trap) begin $display("CPU STOPPED"); $fatal; end
endmodule
