/* Functional test for the boot-to-BRAM sequence.
 *
 * Drives the SoC against picosoc's behavioural flash model preloaded with the
 * simulation firmware, and asserts the whole boot chain:
 *   - the very first instruction fetch targets the flash window at 0x00400000
 *   - the bootloader reads the payload over SPI
 *   - execution crosses from the flash window into BRAM
 *   - .data survived the copy and .bss was zeroed  (reported over the UART)
 *   - the application drives changing LED patterns
 */

`timescale 1ns / 1ps

module tb_soc;

    localparam integer CLK_PERIOD = 20;                 /* 50 MHz */
    localparam integer UART_DIV   = 4;                  /* must match SIM_DEFS in fw/Makefile */
    localparam integer BIT_NS     = (UART_DIV + 2) * CLK_PERIOD;
    localparam integer TIMEOUT_NS = 20_000_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    wire        trap;
    wire [15:0] leds;
    wire        ser_tx;
    reg         ser_rx = 1'b1;

    wire flash_csb, flash_clk;
    wire io0_oe, io1_oe, io2_oe, io3_oe;
    wire io0_do, io1_do, io2_do, io3_do;

    wire [3:0] dq;

    soc dut (
        .clk    (clk),
        .resetn (resetn),
        .trap   (trap),
        .leds   (leds),
        .ser_tx (ser_tx),
        .ser_rx (ser_rx),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (io0_oe), .flash_io1_oe (io1_oe),
        .flash_io2_oe (io2_oe), .flash_io3_oe (io3_oe),
        .flash_io0_do (io0_do), .flash_io1_do (io1_do),
        .flash_io2_do (io2_do), .flash_io3_do (io3_do),
        .flash_io0_di (dq[0]),  .flash_io1_di (dq[1]),
        .flash_io2_di (dq[2]),  .flash_io3_di (dq[3])
    );

    /* The pad tristates that rtl/top.v builds out of IOBUF primitives. */
    assign dq[0] = io0_oe ? io0_do : 1'bz;
    assign dq[1] = io1_oe ? io1_do : 1'bz;
    assign dq[2] = io2_oe ? io2_do : 1'bz;
    assign dq[3] = io3_oe ? io3_do : 1'bz;

    spiflash flash_model (
        .csb (flash_csb),
        .clk (flash_clk),
        .io0 (dq[0]),
        .io1 (dq[1]),
        .io2 (dq[2]),
        .io3 (dq[3])
    );

    /* ---------------- observers ---------------- */

    integer errors        = 0;
    integer led_changes   = 0;
    integer flash_reads   = 0;
    reg     saw_first     = 1'b0;
    reg     in_bram       = 1'b0;
    reg [15:0] last_leds  = 16'hffff;
    reg [23:0] last3     = 24'h0;      /* rolling window, to spot the "BAD" report */
    integer    uart_col  = 0;
    reg        saw_bad   = 1'b0;

    /* The reset fetch must come from the flash window. */
    always @(posedge clk) begin
        if (resetn && dut.mem_valid && dut.mem_ready && dut.mem_instr && !saw_first) begin
            saw_first <= 1'b1;
            $display("[%8t ns] first instruction fetch @ 0x%08x", $time, dut.mem_addr);
            if (dut.mem_addr !== 32'h0040_0000) begin
                $display("  FAIL: expected reset vector 0x00400000");
                errors = errors + 1;
            end else begin
                $display("  PASS: reset vector is in the flash window");
            end
        end
    end

    /* Execution must cross into BRAM and stay there. */
    always @(posedge clk) begin
        if (resetn && dut.mem_valid && dut.mem_ready && dut.mem_instr) begin
            if (!in_bram && dut.mem_addr < 32'h0000_8000) begin
                in_bram <= 1'b1;
                $display("[%8t ns] execution entered BRAM @ 0x%08x after %0d flash reads",
                         $time, dut.mem_addr, flash_reads);
            end
            if (in_bram && dut.mem_addr[31:21] == 11'd2) begin
                $display("[%8t ns] FAIL: fetched from flash again @ 0x%08x", $time, dut.mem_addr);
                errors = errors + 1;
            end
        end
    end

    always @(posedge clk)
        if (resetn && dut.flash_rd && dut.mem_ready)
            flash_reads <= flash_reads + 1;

    /* The application's walking-bit output. */
    always @(posedge clk) begin
        if (resetn && leds !== last_leds) begin
            last_leds   <= leds;
            led_changes <= led_changes + 1;
            $display("[%8t ns] LEDs = 0x%04x", $time, leds);
        end
    end

    always @(posedge clk)
        if (resetn && trap) begin
            $display("[%8t ns] FAIL: CPU trapped (misaligned or illegal instruction)", $time);
            errors = errors + 1;
            #100 finish_up;
        end

    /* ---------------- UART receiver ---------------- */

    reg [7:0] rx_byte;
    integer   i;

    initial begin
        forever begin
            @(negedge ser_tx);                    /* start bit */
            #(BIT_NS + BIT_NS / 2);               /* centre of bit 0 */
            for (i = 0; i < 8; i = i + 1) begin
                rx_byte[i] = ser_tx;
                #(BIT_NS);
            end
            if (rx_byte == 8'h0a) begin
                if (uart_col != 0) $display("");
                uart_col = 0;
            end else if (rx_byte != 8'h0d) begin
                if (uart_col == 0) $write("[%8t ns] UART: ", $time);
                $write("%c", rx_byte);
                uart_col = uart_col + 1;
                last3 = {last3[15:0], rx_byte};
                if (last3 == "BAD") saw_bad = 1'b1;
            end
        end
    end

    /* ---------------- stimulus ---------------- */

    task finish_up;
        begin
            $display("");
            $display("================ summary ================");
            $display("  flash reads during boot : %0d", flash_reads);
            $display("  entered BRAM            : %0s", in_bram ? "yes" : "NO");
            $display("  LED transitions         : %0d", led_changes);
            $display("  canary report           : %0s", saw_bad ? "BAD" : "OK");
            if (!in_bram)         errors = errors + 1;
            if (led_changes < 4)  errors = errors + 1;
            if (saw_bad)          errors = errors + 1;
            if (errors == 0)
                $display("  RESULT: PASS");
            else
                $display("  RESULT: FAIL (%0d error(s))", errors);
            $display("=========================================");
            $finish;
        end
    endtask

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_soc.vcd");
            $dumpvars(0, tb_soc);
        end

        repeat (20) @(posedge clk);
        resetn <= 1'b1;
        $display("[%8t ns] reset released", $time);

        /* Run until the walking bit has clearly wrapped a few times. */
        wait (led_changes >= 6);
        repeat (100) @(posedge clk);
        finish_up;
    end

    initial begin
        #(TIMEOUT_NS);
        $display("[%8t ns] FAIL: timeout", $time);
        errors = errors + 1;
        finish_up;
    end

endmodule
