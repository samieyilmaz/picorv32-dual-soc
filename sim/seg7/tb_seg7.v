/* Standalone functional test for rtl/seg7/seg7.v.
 *
 * One DUT with SCAN_CYCLES=4, so one digit period is a handful of clocks
 * instead of 50000 -- fast to simulate, while exercising the same
 * prescaler -> strobe -> digit counter -> registered pad reload pipeline
 * as hardware.
 *
 * Same style as sim/gpio/tb_gpio.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump,
 * and stimulus aligned to the DUT's internal `strobe`/`digit` registers,
 * referenced hierarchically.
 *
 * Checks:
 *   1. Reset values: DATA reads 0; pads blanked (seg_n = FF, an_n = F) --
 *      also before the first strobe after reset release.
 *   1b. The panel stays dark if firmware never writes DATA: several scan
 *      periods pass with no write and every cathode must stay high (the
 *      anodes scan, but with no segment lit nothing glows) -- regression
 *      for the reset value ever decoding as a lit digit.
 *   2. DATA read-back: all 32 bits are real, byte-wise wstrb on the four
 *      bytes.
 *   3. Scan sequence: an_n walks the one-hot-active-low pattern, phase n
 *      showing byte n of DATA (digit 0 = rightmost), each for SCAN_CYCLES
 *      clocks, with outputs registered only on the strobe.
 *   4. Raw segment bits reach the pads inverted and in order, all 256
 *      byte values on one digit (bit 0 = A .. bit 6 = G, bit 7 = DP).
 *   5. Outputs hold steady within a digit period: a DATA write lands only
 *      at the next strobe, never mid-digit.
 */

`timescale 1ns / 1ps

module tb_seg7;

    localparam integer CLK_PERIOD    = 10;
    localparam integer SCAN_CYCLES   = 4;
    localparam integer TIMEOUT_NS    = 500_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    reg         sel   = 1'b0;
    reg  [3:0]  wstrb = 4'b0;
    reg  [31:0] wdata = 32'b0;
    wire [31:0] rdata;
    wire [7:0]  seg_n;
    wire [3:0]  an_n;

    seg7 #(.SCAN_CYCLES(SCAN_CYCLES)) dut (
        .clk    (clk),
        .resetn (resetn),
        .sel    (sel),
        .wstrb  (wstrb),
        .wdata  (wdata),
        .rdata  (rdata),
        .seg_n  (seg_n),
        .an_n   (an_n)
    );

    /* ---------------- bookkeeping ---------------- */

    integer errors = 0;
    integer checks = 0;

    task check_eq32;
        input [255:0] label;
        input [31:0]  got;
        input [31:0]  want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got 0x%08x (expected 0x%08x)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    task check_eq8;
        input [255:0] label;
        input [7:0]   got;
        input [7:0]   want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got 0x%02x (expected 0x%02x)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    task check_eq4;
        input [255:0] label;
        input [3:0]   got;
        input [3:0]   want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got %04b (expected %04b)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- reset ---------------- */

    task do_reset;
        begin
            resetn = 1'b0;
            sel = 1'b0; wstrb = 4'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- bus drivers ---------------- */

    task d_write;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            wdata = d; wstrb = be; sel = 1'b1;
            @(posedge clk);
            @(negedge clk);
            sel = 1'b0; wstrb = 4'b0;
        end
    endtask

    task d_read;
        output [31:0] d;
        begin
            @(negedge clk);
            wstrb = 4'b0; sel = 1'b1;
            #1;
            d = rdata;
            @(posedge clk);
            @(negedge clk);
            sel = 1'b0;
        end
    endtask

    /* Advance to just after the strobe edge that loaded digit `d`, so the
     * pad registers show phase `d`: an_n == ~(1 << d), seg_n == that
     * digit's pattern. Sampling #1 past the edge keeps us clear of the
     * NBA updates of that same edge. */
    task wait_phase;
        input [1:0] d;
        begin
            @(posedge clk);
            while (!(dut.strobe && dut.digit == d)) @(posedge clk);
            #1;
        end
    endtask

    reg [31:0] rd;
    integer n;
    
    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_seg7.vcd");
            $dumpvars(0, tb_seg7);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        check_eq8("test1: seg_n blanked in reset", seg_n, 8'hFF);
        check_eq4("test1: an_n blanked in reset",  an_n, 4'hF);

        repeat (SCAN_CYCLES - 2) @(posedge clk);  /* last cycle before 1st strobe */
        #1;
        check_eq8("test1: seg_n blanked before first strobe", seg_n, 8'hFF);
        check_eq4("test1: an_n blanked before first strobe",  an_n, 4'hF);

        d_read(rd);
        check_eq32("test1: DATA reads 0 at reset", rd, 32'h0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 1b. panel stays dark with no firmware write, ever ---- */
        /* DATA resets to 0 = no segment lit, so even though the scan keeps
         * selecting anodes, every cathode must stay high. */
        for (n = 0; n < 4 * SCAN_CYCLES; n = n + 1) begin
            @(posedge clk);
            #1;
            check_eq8("test1b: seg_n stays blank with no write ever", seg_n, 8'hFF);
        end

        $display("[%8t ns] test1b (stays dark unused) done", $time);

        /* ---- 2. DATA read-back / wstrb ---- */
        d_write(32'hFFFF_FFFF, 4'hF);
        d_read(rd);
        check_eq32("test2: all 32 bits are real", rd, 32'hFFFF_FFFF);

        d_write(32'h0000_1234, 4'b0011);              /* bytes 0,1 only */
        d_read(rd);
        check_eq32("test2: byte-wise write keeps bytes 2,3", rd, 32'hFFFF_1234);

        d_write(32'h5678_0000, 4'b1100);              /* bytes 2,3 only */
        d_read(rd);
        check_eq32("test2: upper-bytes write keeps bytes 0,1", rd, 32'h5678_1234);

        d_write(32'h0000_00AA, 4'b0001);              /* byte 0 only */
        d_read(rd);
        check_eq32("test2: single-byte write", rd, 32'h5678_12AA);

        $display("[%8t ns] test2 (DATA read-back/wstrb) done", $time);

        /* ---- 3. scan sequence and digit order ---- */
        /* Distinct raw bytes per digit; the pads are their inversion. */
        d_write(32'h4F5B_063F, 4'hF);                 /* digit3..0 = 4F 5B 06 3F */

        wait_phase(2'd0);
        check_eq4("test3: digit0 anode phase",     an_n,  4'b1110);
        check_eq8("test3: digit0 pattern",         seg_n, ~8'h3F);
        wait_phase(2'd1);
        check_eq4("test3: digit1 anode phase",     an_n,  4'b1101);
        check_eq8("test3: digit1 pattern",         seg_n, ~8'h06);
        wait_phase(2'd2);
        check_eq4("test3: digit2 anode phase",     an_n,  4'b1011);
        check_eq8("test3: digit2 pattern",         seg_n, ~8'h5B);
        wait_phase(2'd3);
        check_eq4("test3: digit3 anode phase",     an_n,  4'b0111);
        check_eq8("test3: digit3 pattern",         seg_n, ~8'h4F);
        wait_phase(2'd0);                            /* wraps round-robin */
        check_eq4("test3: scan wraps to digit0",   an_n,  4'b1110);

        $display("[%8t ns] test3 (scan sequence) done", $time);

        /* ---- 4. every raw byte value reaches the pads, inverted ---- */
        for (n = 0; n < 256; n = n + 1) begin
            d_write({24'h0, n[7:0]}, 4'hF);           /* other digits dark */

            wait_phase(2'd0);
            check_eq8("test4: byte appears inverted on digit 0", seg_n, ~n[7:0]);
            wait_phase(2'd2);
            check_eq8("test4: dark digit stays blank",           seg_n, 8'hFF);
        end

        $display("[%8t ns] test4 (raw bytes) done", $time);

        /* ---- 5. a DATA write lands only at the next strobe ---- */
        d_write(32'h0000_0000, 4'hF);                 /* everything dark */

        wait_phase(2'd0);
        check_eq8("test5: digit0 dark", seg_n, 8'hFF);

        /* Rewrite mid-phase; the pads must not move until the strobe. */
        @(negedge clk);
        wdata = 32'h0000_00FF; wstrb = 4'hF; sel = 1'b1;
        @(posedge clk);
        @(negedge clk);
        sel = 1'b0; wstrb = 4'b0;
        #1;
        check_eq8("test5: pads hold within digit period", seg_n, 8'hFF);

        wait_phase(2'd1);                             /* strobe for digit1 */
        check_eq8("test5: digit1 still dark (byte 1 is 0)", seg_n, 8'hFF);

        wait_phase(2'd0);                             /* digit0 gets the new byte */
        check_eq8("test5: next strobe applies new DATA", seg_n, 8'h00);

        $display("[%8t ns] test5 (write lands at strobe) done", $time);

        finish_up;
    end

    task finish_up;
        begin
            $display("");
            $display("================ summary ================");
            $display("  checks run  : %0d", checks);
            $display("  errors      : %0d", errors);
            if (errors == 0)
                $display("  RESULT: PASS");
            else
                $display("  RESULT: FAIL (%0d error(s))", errors);
            $display("=========================================");
            $finish;
        end
    endtask

    initial begin
        #(TIMEOUT_NS);
        $display("[%8t ns] FAIL: timeout", $time);
        errors = errors + 1;
        finish_up;
    end

endmodule
