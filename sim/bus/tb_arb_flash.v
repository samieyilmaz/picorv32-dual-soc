/* Standalone test for rtl/bus/arb_flash.v: two real rtl/flash/flash_cache.v instances
 * (one per tile, as in rtl/soc/soc.v) sharing one behavioural stand-in for
 * spimemio through the arbiter -- no soc.v, no firmware build.
 *
 * The stand-in (spimemio_model, below) returns sp_rdata = {11'b0, addr}, so
 * every word is self-identifying and each cache's answers are checked
 * against the address its CPU side asked for. It has the real spimemio's
 * combinational ready (valid && addr == rd_addr && rd_valid), its
 * rd_addr+4 fast path (5 cycles instead of 20) and its `jump`: a request for
 * a different address while a word is in flight abandons that word and
 * starts over, so a grant that moved to the other master in the middle of a
 * line fill would show up as a jump (counted, must stay zero) on top of the
 * direct check below.
 *
 * Exercises:
 *   1. a lone master (the other cache held in reset with its CPU side
 *      asking all the time): the held cache never raises sp_valid, the
 *      lone one is passed through in the same cycle it asks, and its reads
 *      are correct -- the configuration rtl/soc/soc.v runs today
 *   2. both caches missing continuously: every read correct, each line
 *      fill keeps the grant from its first beat to its last (no switch in
 *      the middle of a fill, no spimemio jump), and no starvation: a master
 *      that is waiting never sees the other complete more than the one fill
 *      it was already in
 *   2b. round robin proper: after one master was served alone, a miss by
 *      both in the same cycle goes to the other one first
 *   3. a master reset in the middle of its line fill (what CORE1_RUN going
 *      low will do): the arbiter releases it and the other master's next
 *      fill still completes
 */

`timescale 1ns / 1ps

module tb_arb_flash;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 5_000_000;
    localparam integer N_READS    = 64;   /* per master in test 2 */

    reg clk    = 1'b0;
    reg resetn = 1'b0;        /* arbiter, model, cache 0 */
    reg c1_run = 1'b0;        /* cache 1's own reset, like core1_resetn */

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT: two caches, the arbiter, the model ---------------- */

    reg         v0 = 1'b0, v1 = 1'b0;
    reg  [20:0] a0 = 21'd0, a1 = 21'd0;
    wire        r0, r1;
    wire [31:0] d0, d1;

    wire        sp0_valid, sp1_valid, sp0_ready, sp1_ready;
    wire [20:0] sp0_addr,  sp1_addr;
    wire [31:0] sp_rdata;

    wire        s_valid, s_ready;
    wire [20:0] s_addr;
    wire [31:0] s_rdata;

    flash_cache c0 (
        .clk (clk), .resetn (resetn),
        .valid (v0), .ready (r0), .addr (a0), .rdata (d0),
        .sp_valid (sp0_valid), .sp_ready (sp0_ready), .sp_addr (sp0_addr), .sp_rdata (sp_rdata)
    );

    flash_cache c1 (
        .clk (clk), .resetn (resetn && c1_run),
        .valid (v1), .ready (r1), .addr (a1), .rdata (d1),
        .sp_valid (sp1_valid), .sp_ready (sp1_ready), .sp_addr (sp1_addr), .sp_rdata (sp_rdata)
    );

    arb_flash #(.AW(21)) arb (
        .clk (clk), .resetn (resetn),
        .m0_valid (sp0_valid), .m0_ready (sp0_ready), .m0_addr (sp0_addr),
        .m1_valid (sp1_valid), .m1_ready (sp1_ready), .m1_addr (sp1_addr),
        .m_rdata  (sp_rdata),
        .s_valid  (s_valid), .s_ready (s_ready), .s_addr (s_addr), .s_rdata (s_rdata)
    );

    spimemio_model mem (
        .clk (clk), .resetn (resetn),
        .valid (s_valid), .ready (s_ready), .addr (s_addr), .rdata (s_rdata)
    );

    /* ---------------- bookkeeping ---------------- */

    integer errors = 0;
    integer checks = 0;

    task check;
        input cond;
        input [8*100-1:0] msg;
        begin
            checks = checks + 1;
            if (!cond) begin
                $display("  FAIL: %0s", msg);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- bus monitors (always on) ---------------- */

    /* The master the arbiter is granting this cycle, seen from outside:
     * whoever's sp_ready can rise. arb.grant is read directly because a
     * granted master waiting on the model has sp_ready low. */
    wire g = arb.grant;

    /* No switch inside a line fill: once a master has been granted while
     * asking, it must stay granted on every cycle until its sp_valid falls.
     * owned0/owned1 track "this held sp_valid has been granted". */
    reg owned0 = 1'b0, owned1 = 1'b0;
    integer midfill_switches = 0;

    always @(posedge clk) begin
        if (!resetn) begin
            owned0 <= 1'b0;
            owned1 <= 1'b0;
        end else begin
            if (owned0 && sp0_valid && g != 1'b0) midfill_switches = midfill_switches + 1;
            if (owned1 && sp1_valid && g != 1'b1) midfill_switches = midfill_switches + 1;
            owned0 <= sp0_valid && (owned0 || g == 1'b0);
            owned1 <= sp1_valid && (owned1 || g == 1'b1);
        end
    end

    /* A held cache must be silent. */
    integer held_sp1_cycles = 0;
    always @(posedge clk)
        if (!c1_run && sp1_valid) held_sp1_cycles = held_sp1_cycles + 1;

    /* A lone request passes through in the cycle it is raised. */
    integer lone_delays = 0;
    always @(posedge clk)
        if (resetn && sp0_valid && !sp1_valid && !(s_valid && g == 1'b0))
            lone_delays = lone_delays + 1;

    /* Fairness: a fill completes on its fourth sp_ready beat. For each
     * master, count the other's completed fills while it sits waiting
     * (sp_valid high, not yet granted); round robin allows at most one --
     * the fill that was already running when it started to ask. */
    integer beats0 = 0, beats1 = 0;
    integer fills0 = 0, fills1 = 0;
    integer waitfills0 = 0, waitfills1 = 0, max_waitfills = 0;

    always @(posedge clk) begin
        if (!sp0_valid || owned0 || g == 1'b0) waitfills0 = 0;
        if (!sp1_valid || owned1 || g == 1'b1) waitfills1 = 0;
        if (sp0_ready) begin
            beats0 = beats0 + 1;
            if (beats0 % 4 == 0) begin
                fills0 = fills0 + 1;
                if (sp1_valid && !owned1) waitfills1 = waitfills1 + 1;
            end
        end
        if (sp1_ready) begin
            beats1 = beats1 + 1;
            if (beats1 % 4 == 0) begin
                fills1 = fills1 + 1;
                if (sp0_valid && !owned0) waitfills0 = waitfills0 + 1;
            end
        end
        if (waitfills0 > max_waitfills) max_waitfills = waitfills0;
        if (waitfills1 > max_waitfills) max_waitfills = waitfills1;
    end

    /* ---------------- CPU-side drivers ---------------- */

    /* Distinct line per read, so every read misses: the set walks forward
     * and the tag differs per master, so the two never share a line. */
    function [20:0] miss_addr;
        input integer master;
        input integer n;
        begin
            miss_addr = {10'd100 + master[9:0] + 10'd2 * n[9:0], n[6:0], n[1:0], 2'b00};
        end
    endfunction

    integer bad0 = 0, bad1 = 0;
    integer done0 = 0, done1 = 0;

    task read0;
        input [20:0] a;
        begin
            @(negedge clk); a0 = a; v0 = 1'b1;
            @(posedge clk); while (!r0) @(posedge clk);
            if (d0 !== {11'b0, a}) begin
                bad0 = bad0 + 1;
                $display("  FAIL: cache 0 read 0x%05x -> 0x%08x", a, d0);
            end
            @(negedge clk); v0 = 1'b0;
            done0 = done0 + 1;
        end
    endtask

    task read1;
        input [20:0] a;
        begin
            @(negedge clk); a1 = a; v1 = 1'b1;
            @(posedge clk); while (!r1) @(posedge clk);
            if (d1 !== {11'b0, a}) begin
                bad1 = bad1 + 1;
                $display("  FAIL: cache 1 read 0x%05x -> 0x%08x", a, d1);
            end
            @(negedge clk); v1 = 1'b0;
            done1 = done1 + 1;
        end
    endtask

    /* ---------------- stimulus ---------------- */

    integer i;
    integer f0_before;

    /* Which master completed the first fill since this was set to -1. */
    integer first_fill = -1;
    always @(posedge clk) begin
        if (first_fill == -1 && sp0_ready && beats0 % 4 == 3) first_fill = 0;
        if (first_fill == -1 && sp1_ready && beats1 % 4 == 3) first_fill = 1;
    end

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_arb_flash.vcd");
            $dumpvars(0, tb_arb_flash);
        end

        repeat (5) @(posedge clk);
        @(negedge clk);
        resetn = 1'b1;

        /* ---- 1. lone master, the other held in reset but asking ---- */
        @(negedge clk);
        a1 = miss_addr(1, 0);
        v1 = 1'b1;                    /* cache 1's CPU side asks all along */
        for (i = 0; i < 8; i = i + 1)
            read0(miss_addr(0, i));
        check(bad0 == 0, "test1: lone master's reads are correct");
        check(held_sp1_cycles == 0, "test1: held cache never raised sp_valid");
        check(lone_delays == 0, "test1: lone request passed through in the same cycle");
        check(fills1 == 0 && beats1 == 0, "test1: held cache never got an sp_ready beat");
        $display("[%8t ns] test1 (lone master, other held) done: fills0=%0d", $time, fills0);
        @(negedge clk);
        v1 = 1'b0;

        /* ---- 2. both masters missing continuously ---- */
        c1_run = 1'b1;
        @(negedge clk);
        done0 = 0; done1 = 0;
        fork
            for (integer k = 0; k < N_READS; k = k + 1) read0(miss_addr(0, 16 + k));
            for (integer k = 0; k < N_READS; k = k + 1) read1(miss_addr(1, 16 + k));
        join
        check(bad0 == 0 && bad1 == 0, "test2: every read of both caches is correct");
        check(done0 == N_READS && done1 == N_READS, "test2: both masters finished all reads");
        check(midfill_switches == 0, "test2: no grant switch in the middle of a line fill");
        check(mem.jumps == 0, "test2: spimemio never had a fill interrupted (no jump)");
        check(max_waitfills <= 1, "test2: a waiting master never saw the other complete two fills");
        check(max_waitfills == 1, "test2: the masters did contend (someone waited out a fill)");
        $display("[%8t ns] test2 (contention) done: fills0=%0d fills1=%0d max_waitfills=%0d jumps=%0d",
                 $time, fills0, fills1, max_waitfills, mem.jumps);

        /* ---- 2b. round robin on simultaneous requests ----
         * After a fill served master m alone, both caches miss in the same
         * cycle: the grant must go to the other master first. A fixed
         * priority would pass test 2 -- each cache drops sp_valid for a
         * couple of cycles between fills, which already lets the waiting
         * one in -- so this is where the "round" in round robin is checked. */
        for (i = 0; i < 2; i = i + 1) begin
            if (i == 0) read0(miss_addr(0, 120)); else read1(miss_addr(1, 120));
            repeat (3) @(negedge clk);
            first_fill = -1;
            fork
                read0(miss_addr(0, 121 + i));
                read1(miss_addr(1, 121 + i));
            join
            check(first_fill == 1 - i, "test2b: simultaneous misses -- the master not served last goes first");
        end
        check(bad0 == 0 && bad1 == 0, "test2b: every read of both caches is correct");
        $display("[%8t ns] test2b (round robin) done", $time);

        /* ---- 3. master 1 reset in the middle of its line fill ---- */
        fork
            begin
                @(negedge clk); a1 = miss_addr(1, 200); v1 = 1'b1;
                /* wait until cache 1 owns the flash and has had one beat */
                @(posedge clk); while (!sp1_ready) @(posedge clk);
                @(negedge clk); c1_run = 1'b0; v1 = 1'b0;
            end
            begin
                @(negedge clk);
                f0_before = fills0;
                read0(miss_addr(0, 200));
            end
        join
        check(bad0 == 0, "test3: master 0 still reads correctly after master 1's reset");
        check(fills0 == f0_before + 1, "test3: master 0's fill completed");
        check(!sp1_valid, "test3: reset master dropped sp_valid");
        $display("[%8t ns] test3 (reset mid-fill) done", $time);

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

/* ---------------------------------------------------------------------
 * Behavioural stand-in for spimemio, for this testbench only.
 *
 * rdata = {11'b0, rd_addr}: self-identifying words. ready has the real
 * spimemio's combinational shape (valid && addr == rd_addr && rd_valid).
 * A request is fetched in LATENCY_FAST cycles if it is the word after the
 * last one delivered (spimemio's rd_addr+4 streaming), LATENCY_COLD
 * otherwise. Unlike tb_flash_cache's stub, a change of address while a word
 * is in flight is honoured the way spimemio's `jump` does it: the word is
 * abandoned and the new address started from cold -- and counted in
 * `jumps`, since with the arbiter in front it can only happen if the grant
 * moved in the middle of a fill.
 * ---------------------------------------------------------------------
 */
module spimemio_model (
    input             clk,
    input             resetn,
    input             valid,
    output            ready,
    input      [20:0] addr,
    output     [31:0] rdata
);
    localparam integer LATENCY_COLD = 20;
    localparam integer LATENCY_FAST = 5;

    reg [20:0] rd_addr;
    reg        rd_valid;
    reg        busy;
    reg [20:0] wait_addr;
    integer    wait_cnt;
    integer    jumps;

    assign ready = valid && rd_valid && (addr == rd_addr);
    assign rdata = {11'b0, rd_addr};

    always @(posedge clk) begin
        if (!resetn) begin
            rd_valid <= 1'b0;
            busy     <= 1'b0;
            jumps    = 0;
        end else if (busy && valid && addr != wait_addr) begin
            /* address changed under an in-flight word */
            jumps     = jumps + 1;
            wait_addr <= addr;
            wait_cnt  <= LATENCY_COLD - 1;
        end else if (busy) begin
            if (wait_cnt == 0) begin
                rd_addr  <= wait_addr;
                rd_valid <= 1'b1;
                busy     <= 1'b0;
            end else
                wait_cnt <= wait_cnt - 1;
        end else if (valid && !(rd_valid && addr == rd_addr)) begin
            wait_addr <= addr;
            wait_cnt  <= (rd_valid && addr == rd_addr + 21'd4) ? LATENCY_FAST - 1 : LATENCY_COLD - 1;
            rd_valid  <= 1'b0;
            busy      <= 1'b1;
        end
    end
endmodule
