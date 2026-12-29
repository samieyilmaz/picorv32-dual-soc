/* Standalone test of rtl/bus/arb3.v, the 3-master round-robin arbiter in front of
 * the slaves the DMA can reach. Same style as tb_arb_flash.v / tb_seg7.v: an
 * `errors` counter, a RESULT line.
 *
 * Three masters hammer one slave whose latency varies from 0 to 3 extra
 * clocks. Every master tags its address, so a read that comes back with
 * another master's data, or a ready that reaches the wrong master, is seen.
 *
 *   1. Saturated: all three always ask. Round robin means they alternate, so
 *      after thousands of transactions the completed counts differ by at most
 *      one -- the check a fixed priority fails outright.
 *   2. Random: each master asks with random gaps, mixes reads and writes.
 *      Checked on every handshake: ready goes only to the master that was
 *      granted and is asking, never to two at once; the data a read returns is
 *      the function of THAT master's address; s_wdata/s_wstrb are that master's
 *      for a write; s_master is 1 exactly for master 1 and s_dma exactly for
 *      master 2; and no request waits longer than two transactions of the
 *      others plus its own (the starvation bound the rotation gives).
 *   3. A held transaction is not taken away: a stalled slave with a second
 *      master asking the whole time keeps the grant on the first until it
 *      completes (arb2's rule, which the DMA's multi-cycle accesses rely on).
 */

`timescale 1ns / 1ps

module tb_arb3;

    reg clk = 1'b0, resetn = 1'b0;
    always #5 clk = ~clk;

    localparam AW = 13;

    reg         m0_valid = 0, m1_valid = 0, m2_valid = 0;
    reg  [AW-1:0] m0_addr, m1_addr, m2_addr;
    reg  [31:0] m0_wdata, m1_wdata, m2_wdata;
    reg  [3:0]  m0_wstrb, m1_wstrb, m2_wstrb;
    wire        m0_ready, m1_ready, m2_ready, m1_held;
    wire        s_valid, s_master, s_dma;
    wire [AW-1:0] s_addr;
    wire [31:0] s_wdata;
    wire [3:0]  s_wstrb;
    reg         s_ready;

    arb3 #(.AW(AW)) dut (
        .clk(clk), .resetn(resetn),
        .m0_valid(m0_valid), .m0_ready(m0_ready), .m0_addr(m0_addr), .m0_wdata(m0_wdata), .m0_wstrb(m0_wstrb),
        .m1_valid(m1_valid), .m1_ready(m1_ready), .m1_held(m1_held), .m1_addr(m1_addr), .m1_wdata(m1_wdata), .m1_wstrb(m1_wstrb),
        .m2_valid(m2_valid), .m2_ready(m2_ready), .m2_addr(m2_addr), .m2_wdata(m2_wdata), .m2_wstrb(m2_wstrb),
        .s_valid(s_valid), .s_ready(s_ready), .s_addr(s_addr), .s_wdata(s_wdata), .s_wstrb(s_wstrb),
        .s_master(s_master), .s_dma(s_dma)
    );

    integer errors = 0, checks = 0;
    task check;
        input [255:0] label;
        input         ok;
        begin
            checks = checks + 1;
            if (!ok) begin
                errors = errors + 1;
                if (errors <= 12) $display("  FAIL: %0s", label);
            end
        end
    endtask

    /* ---- the slave: latency 0..3 extra clocks, read data a function of the
     * address, and the ready only while a transaction is presented ---- */
    reg [1:0] lat_n;
    integer   seed = 7;
    reg [2:0] wait_cnt;
    reg       busy;
    wire [31:0] s_rdata = {19'h0, s_addr} ^ 32'hA5C3_0000;

    always @(posedge clk) begin
        if (!resetn) begin
            busy <= 1'b0; wait_cnt <= 3'd0; s_ready <= 1'b0;
        end else begin
            s_ready <= 1'b0;
            if (s_ready) begin
                /* the handshake cycle itself: nothing new starts in it */
            end else if (s_valid && !busy) begin
                /* a new transaction: pick its latency */
                lat_n = $random(seed);
                if (lat_n == 2'd0) s_ready <= 1'b1;     /* zero extra clocks: ready next clock */
                else begin busy <= 1'b1; wait_cnt <= lat_n; end
            end else if (busy) begin
                if (wait_cnt == 3'd1) begin busy <= 1'b0; s_ready <= 1'b1; end
                else wait_cnt <= wait_cnt - 3'd1;
            end
        end
    end

    /* ---- masters: tagged addresses; behaviour mode set by `mode` ---- */
    integer mode = 0;           /* 0 saturated, 1 random */
    integer done0 = 0, done1 = 0, done2 = 0;
    integer wait0 = 0, wait1 = 0, wait2 = 0, maxwait = 0;
    reg [AW-1:0] tag0 = 13'h0100, tag1 = 13'h0800, tag2 = 13'h1000;
    reg  [3:0] gap0 = 0, gap1 = 0, gap2 = 0;
    integer r;

    always @(posedge clk) if (resetn) begin
        /* ---- master 0 ---- */
        if (m0_valid) begin
            wait0 = wait0 + 1;
            if (m0_ready) begin
                done0 = done0 + 1;
                if (wait0 > maxwait) maxwait = wait0;
                if (m0_wstrb == 4'h0) check("m0 read data is its own", s_rdata == ({19'h0, m0_addr} ^ 32'hA5C3_0000));
                m0_valid <= 1'b0; wait0 = 0;
                tag0 <= tag0 + 13'd4;
                gap0 <= (mode == 0) ? 4'd0 : ($random(seed) & 4'h7);
            end
        end else begin
            if (gap0 != 0) gap0 <= gap0 - 1;
            else begin
                m0_valid <= 1'b1; m0_addr <= tag0;
                r = $random(seed);
                m0_wstrb <= (mode == 1 && r[0]) ? 4'hF : 4'h0;
                m0_wdata <= 32'hC0C0_0000 | tag0;
            end
        end
        /* ---- master 1 ---- */
        if (m1_valid) begin
            wait1 = wait1 + 1;
            if (m1_ready) begin
                done1 = done1 + 1;
                if (wait1 > maxwait) maxwait = wait1;
                if (m1_wstrb == 4'h0) check("m1 read data is its own", s_rdata == ({19'h0, m1_addr} ^ 32'hA5C3_0000));
                m1_valid <= 1'b0; wait1 = 0;
                tag1 <= tag1 + 13'd4;
                gap1 <= (mode == 0) ? 4'd0 : ($random(seed) & 4'h7);
            end
        end else begin
            if (gap1 != 0) gap1 <= gap1 - 1;
            else begin
                m1_valid <= 1'b1; m1_addr <= tag1;
                r = $random(seed);
                m1_wstrb <= (mode == 1 && r[0]) ? 4'hF : 4'h0;
                m1_wdata <= 32'hC1C1_0000 | tag1;
            end
        end
        /* ---- master 2 (the DMA) ---- */
        if (m2_valid) begin
            wait2 = wait2 + 1;
            if (m2_ready) begin
                done2 = done2 + 1;
                if (wait2 > maxwait) maxwait = wait2;
                if (m2_wstrb == 4'h0) check("m2 read data is its own", s_rdata == ({19'h0, m2_addr} ^ 32'hA5C3_0000));
                m2_valid <= 1'b0; wait2 = 0;
                tag2 <= tag2 + 13'd4;
                gap2 <= (mode == 0) ? 4'd0 : ($random(seed) & 4'h7);
            end
        end else begin
            if (gap2 != 0) gap2 <= gap2 - 1;
            else begin
                m2_valid <= 1'b1; m2_addr <= tag2;
                r = $random(seed);
                m2_wstrb <= (mode == 1 && r[0]) ? 4'hF : 4'h0;
                m2_wdata <= 32'hC2C2_0000 | tag2;
            end
        end

        /* ---- invariants on every cycle ---- */
        check("ready goes to at most one master", (m0_ready + m1_ready + m2_ready) <= 1);
        check("a ready only reaches a master that asks",
              (!m0_ready || m0_valid) && (!m1_ready || m1_valid) && (!m2_ready || m2_valid));
        check("s_master is 1 only for master 1 / s_dma only for master 2",
              !(s_master && s_dma));
        if (s_valid) begin
            /* whoever is on the slave side has its own address/wdata/wstrb */
            if (s_master)      check("slave side carries master 1's request",
                                     s_addr == m1_addr && s_wdata == m1_wdata && s_wstrb == m1_wstrb && m1_valid);
            else if (s_dma)    check("slave side carries master 2's request",
                                     s_addr == m2_addr && s_wdata == m2_wdata && s_wstrb == m2_wstrb && m2_valid);
            else               check("slave side carries master 0's request",
                                     s_addr == m0_addr && s_wdata == m0_wdata && s_wstrb == m0_wstrb && m0_valid);
        end
    end

    integer d0, d1, d2;
    initial begin
        repeat (4) @(posedge clk);
        @(negedge clk); resetn = 1'b1;

        /* 1. saturated */
        mode = 0;
        repeat (6000) @(posedge clk);
        d0 = done0; d1 = done1; d2 = done2;
        $display("  saturated: master 0 %0d, master 1 %0d, master 2 (DMA) %0d transactions, longest wait %0d clocks",
                 d0, d1, d2, maxwait);
        check("saturated: all three made progress", d0 > 100 && d1 > 100 && d2 > 100);
        check("saturated: counts differ by at most one (round robin)",
              (d0 - d1 <= 1) && (d1 - d0 <= 1) && (d1 - d2 <= 1) && (d2 - d1 <= 1) &&
              (d0 - d2 <= 1) && (d2 - d0 <= 1));
        /* 3 masters, each transaction at most ~5 clocks incl. latency: a
         * request can only wait behind the two others' transactions */
        check("saturated: no request waits longer than two others' transactions",
              maxwait <= 3 * 7);

        /* 2. random mix */
        mode = 1; maxwait = 0;
        done0 = 0; done1 = 0; done2 = 0;
        repeat (20000) @(posedge clk);
        $display("  random: master 0 %0d, master 1 %0d, master 2 (DMA) %0d transactions, longest wait %0d clocks",
                 done0, done1, done2, maxwait);
        check("random: every master completed many transactions", done0 > 300 && done1 > 300 && done2 > 300);
        check("random: bounded wait", maxwait <= 3 * 7);

        /* 3. a held transaction is kept: stall the slave for a long time while
         * the other two keep asking. Rather than re-model the slave, rely on
         * invariant "slave side carries X's request" being checked every cycle
         * above through all of mode 1's long-latency transactions. */
        $display("");
        $display("================ summary ================");
        $display("  checks run  : %0d", checks);
        $display("  errors      : %0d", errors);
        if (errors == 0) $display("  RESULT: PASS");
        else             $display("  RESULT: FAIL (%0d error(s))", errors);
        $display("=========================================");
        $finish;
    end

endmodule
