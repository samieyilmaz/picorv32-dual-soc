/* Standalone functional test for rtl/seg7.v.
 *
 * One DUT with SCAN_CYCLES=4, so one digit period is a handful of clocks
 * instead of 50000 -- fast to simulate, while exercising the same
 * prescaler -> strobe -> digit counter -> registered pad reload pipeline
 * as hardware.
 *
 * Same style as sim/tb_gpio_in.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump,
 * and stimulus aligned to the DUT's internal `strobe`/`digit` registers,
 * referenced hierarchically.
 *
 * Checks:
 *   1. Reset values: DATA reads 0; pads blanked (seg_n = FF, an_n = F) --
 *      also before the first strobe after reset release.
 *   1b. The panel stays dark indefinitely if firmware never writes DATA --
 *       not just for the first millisecond: several scan periods pass
 *       with no write and the pads must still read blanked, regression
 *       for a bug where DATA's all-zero reset value decoded as "0000"
 *       the moment the free-running scan strobe first fired.
 *   2. DATA read-back: bits [31:20] read 0 and ignore writes; byte-wise
 *      wstrb on the three real bytes.
 *   3. Scan sequence: an_n walks the one-hot-active-low pattern, phase n
 *      showing nibble n of DATA (digit 0 = rightmost), each for
 *      SCAN_CYCLES clocks, with outputs registered only on the strobe.
 *   4. The full hex -> 7-segment table, all 16 patterns, with DP on one
 *      digit and off another in the same pass.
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

    /* ---------------- expected pattern table ----------------
     * Independent restatement of the standard active-low hex table
     * (bit 0 = A .. bit 6 = G), in hex rather than binary so a typo in
     * either copy cannot be the same typo in both.
     */
    function [6:0] seg_pattern;
        input [3:0] n;
        begin
            case (n)
                4'h0: seg_pattern = 7'h40;
                4'h1: seg_pattern = 7'h79;
                4'h2: seg_pattern = 7'h24;
                4'h3: seg_pattern = 7'h30;
                4'h4: seg_pattern = 7'h19;
                4'h5: seg_pattern = 7'h12;
                4'h6: seg_pattern = 7'h02;
                4'h7: seg_pattern = 7'h78;
                4'h8: seg_pattern = 7'h00;
                4'h9: seg_pattern = 7'h10;
                4'hA: seg_pattern = 7'h08;
                4'hB: seg_pattern = 7'h03;
                4'hC: seg_pattern = 7'h46;
                4'hD: seg_pattern = 7'h21;
                4'hE: seg_pattern = 7'h06;
                4'hF: seg_pattern = 7'h0E;
            endcase
        end
    endfunction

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
    reg [3:0] nib;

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
        /* Regression for the bug the "used" gate (rtl/seg7.v) fixes:
         * without it, the free-running scan strobe unconditionally
         * reloads the pad registers from DATA every SCAN_CYCLES clocks --
         * and DATA resets to 0, which decodes as "0" on every digit, so
         * the panel would start showing "0000" on its own the moment the
         * first strobe fired, even though nothing ever wrote to it. Let
         * several full scan periods pass with sel held low throughout and
         * confirm the pads never move off their blanked reset value. */
        repeat (4 * SCAN_CYCLES) @(posedge clk);
        #1;
        check_eq8("test1b: seg_n stays blank with no write ever", seg_n, 8'hFF);
        check_eq4("test1b: an_n stays blank with no write ever",  an_n,  4'hF);

        $display("[%8t ns] test1b (stays dark unused) done", $time);

        /* ---- 2. DATA read-back / wstrb / clipping ---- */
        d_write(32'hFFFF_FFFF, 4'hF);
        d_read(rd);
        check_eq32("test2: bits above [19:0] clip off", rd, 32'h000F_FFFF);

        d_write(32'h0000_1234, 4'b0011);              /* bytes 0,1 only */
        d_read(rd);
        check_eq32("test2: byte-wise write keeps DP byte", rd, 32'h000F_1234);

        d_write(32'hFFFF_FFFF, 4'b0100);              /* DP byte only */
        d_read(rd);
        check_eq32("test2: DP byte write keeps digits", rd, 32'h000F_1234);

        d_write(32'hFFFF_FFFF, 4'b1000);              /* byte 3: nothing there */
        d_read(rd);
        check_eq32("test2: byte 3 write ignored", rd, 32'h000F_1234);

        $display("[%8t ns] test2 (DATA read-back/wstrb) done", $time);

        /* ---- 3. scan sequence, digit order, DP placement ---- */
        /* Distinct nibbles 1..4, DP on digit 1 only. */
        d_write(32'h0002_1234, 4'hF);

        wait_phase(2'd0);
        check_eq4("test3: digit0 anode phase",     an_n,       4'b1110);
        check_eq8("test3: digit0 pattern (4)",     seg_n,      {1'b1, seg_pattern(4'h4)});
        wait_phase(2'd1);
        check_eq4("test3: digit1 anode phase",     an_n,       4'b1101);
        check_eq8("test3: digit1 pattern (3)+DP",  seg_n,      {1'b0, seg_pattern(4'h3)});
        wait_phase(2'd2);
        check_eq4("test3: digit2 anode phase",     an_n,       4'b1011);
        check_eq8("test3: digit2 pattern (2)",     seg_n,      {1'b1, seg_pattern(4'h2)});
        wait_phase(2'd3);
        check_eq4("test3: digit3 anode phase",     an_n,       4'b0111);
        check_eq8("test3: digit3 pattern (1)",     seg_n,      {1'b1, seg_pattern(4'h1)});
        wait_phase(2'd0);                            /* wraps round-robin */
        check_eq4("test3: scan wraps to digit0",   an_n,       4'b1110);

        $display("[%8t ns] test3 (scan sequence) done", $time);

        /* ---- 4. the whole hex table, DP on/off in one pass ---- */
        for (n = 0; n < 16; n = n + 1) begin
            nib = n[3:0];
            d_write({4'h0, 4'h1, nib, nib, nib, nib}, 4'hF); /* DP digit0 only */

            wait_phase(2'd0);
            check_eq8("test4: pattern follows table", seg_n, {1'b0, seg_pattern(nib)});
            wait_phase(2'd2);
            check_eq8("test4: DP off on other digits", seg_n, {1'b1, seg_pattern(nib)});
        end

        $display("[%8t ns] test4 (hex table) done", $time);

        /* ---- 5. a DATA write lands only at the next strobe ---- */
        d_write(32'h0000_0000, 4'hF);                 /* all-zero digits */

        wait_phase(2'd0);
        check_eq8("test5: digit0 shows 0", seg_n, {1'b1, seg_pattern(4'h0)});

        /* Rewrite mid-phase; the pads must not move until the strobe. */
        @(negedge clk);
        wdata = 32'h0000_00FF; wstrb = 4'hF; sel = 1'b1;
        @(posedge clk);
        @(negedge clk);
        sel = 1'b0; wstrb = 4'b0;
        #1;
        check_eq8("test5: pads hold within digit period", seg_n, {1'b1, seg_pattern(4'h0)});

        wait_phase(2'd1);                             /* strobe for digit1 */
        check_eq8("test5: next strobe applies new DATA", seg_n, {1'b1, seg_pattern(4'hF)});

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
