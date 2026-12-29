/* Standalone functional test for rtl/flash/flash_cache.v.
 *
 * Instantiates flash_cache alone against a trivial behavioural stand-in for
 * spimemio (spimemio_stub, below) that returns sp_rdata = {11'b0, sp_addr}
 * -- every word is self-identifying, so a read's correctness is checked by
 * comparing rdata against the address that was requested. The stub models
 * the same combinational-ready handshake shape as the real spimemio
 * (ready = valid && addr==rd_addr && rd_valid) and the same rd_addr+4 fast
 * path, with a large latency gap between the two (20 vs 5 cycles) so the
 * fill FSM's handshake -- not just its steady-state behaviour -- is
 * actually exercised.
 *
 * Exercises, using the hits/misses instrumentation counters built into
 * flash_cache:
 *   1. a cold read costs exactly one fill and returns the right word
 *   2. the other three words of that line then hit
 *   3. 4-way associativity: five tags aliasing one set cost five fills,
 *      and the four most recently filled stay resident (round-robin
 *      victim selection evicts the oldest, not everything)
 *   4. two interleaved streams in one set (.text + .rodata aliasing)
 *      stay resident across many alternating accesses
 *   5. reset clears all valid bits
 */

`timescale 1ns / 1ps

module tb_flash_cache;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 2_000_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    reg         valid = 1'b0;
    wire        ready;
    reg  [20:0] addr  = 21'd0;
    wire [31:0] rdata;

    wire        sp_valid;
    wire        sp_ready;
    wire [20:0] sp_addr;
    wire [31:0] sp_rdata;

    flash_cache dut (
        .clk      (clk),
        .resetn   (resetn),
        .valid    (valid),
        .ready    (ready),
        .addr     (addr),
        .rdata    (rdata),
        .sp_valid (sp_valid),
        .sp_ready (sp_ready),
        .sp_addr  (sp_addr),
        .sp_rdata (sp_rdata)
    );

    spimemio_stub mem (
        .clk      (clk),
        .resetn   (resetn),
        .sp_valid (sp_valid),
        .sp_ready (sp_ready),
        .sp_addr  (sp_addr),
        .sp_rdata (sp_rdata)
    );

    /* ---------------- address helper ----------------
     * addr[1:0] byte-in-word (always 0, fills are whole words)
     * addr[3:2] word-in-line, addr[10:4] set, addr[20:11] tag
     */
    function [20:0] mk_addr;
        input [9:0] tag_;
        input [6:0] set_;
        input [1:0] word_;
        begin
            mk_addr = {tag_, set_, word_, 2'b00};
        end
    endfunction

    /* ---------------- bookkeeping ---------------- */

    integer errors = 0;
    integer checks = 0;

    reg [31:0] rdata_captured;

    /* ---------------- CPU-side driver ---------------- */

    task read_word;
        input [20:0] a;
        begin
            @(negedge clk);
            addr  = a;
            valid = 1'b1;
            @(posedge clk);
            while (!ready) @(posedge clk);
            rdata_captured = rdata;
            @(negedge clk);
            valid = 1'b0;
        end
    endtask

    task expect_word;
        input [20:0] a;
        begin
            read_word(a);
            checks = checks + 1;
            if (rdata_captured !== {11'b0, a}) begin
                $display("  FAIL: addr 0x%05x -> rdata 0x%08x (expected 0x%08x)",
                          a, rdata_captured, {11'b0, a});
                errors = errors + 1;
            end
        end
    endtask

    task expect_misses_delta;
        input [255:0] label;
        input integer before;
        input integer want_delta;
        integer got;
        begin
            checks = checks + 1;
            got = dut.misses - before;
            if (got !== want_delta) begin
                $display("  FAIL: %0s -- misses delta %0d (expected %0d)",
                          label, got, want_delta);
                errors = errors + 1;
            end
        end
    endtask

    task do_reset;
        begin
            resetn = 1'b0;
            valid  = 1'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- stimulus ---------------- */

    integer misses_before, hits_before;
    integer i;

    reg [20:0] a_tag1, a_tag2, a_tag3, a_tag4, a_tag5;
    reg [20:0] a_text, a_rodata;

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_flash_cache.vcd");
            $dumpvars(0, tb_flash_cache);
        end

        do_reset;
        $display("[%8t ns] reset released", $time);

        /* ---- 1. cold read: exactly one fill, correct word ---- */
        misses_before = dut.misses;
        expect_word(mk_addr(10'd1, 7'd5, 2'd0));
        expect_misses_delta("test1: cold read", misses_before, 1);
        $display("[%8t ns] test1 (cold read) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* ---- 2. other three words of the same line hit ---- */
        misses_before = dut.misses;
        hits_before   = dut.hits;
        expect_word(mk_addr(10'd1, 7'd5, 2'd1));
        expect_word(mk_addr(10'd1, 7'd5, 2'd2));
        expect_word(mk_addr(10'd1, 7'd5, 2'd3));
        expect_misses_delta("test2: rest of line hits", misses_before, 0);
        checks = checks + 1;
        if ((dut.hits - hits_before) !== 3) begin
            $display("  FAIL: test2 -- hits delta %0d (expected 3)", dut.hits - hits_before);
            errors = errors + 1;
        end
        $display("[%8t ns] test2 (line hits) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* ---- 3. 4-way associativity: 5 tags aliasing one set ---- */
        a_tag1 = mk_addr(10'd101, 7'd9, 2'd0);
        a_tag2 = mk_addr(10'd102, 7'd9, 2'd0);
        a_tag3 = mk_addr(10'd103, 7'd9, 2'd0);
        a_tag4 = mk_addr(10'd104, 7'd9, 2'd0);
        a_tag5 = mk_addr(10'd105, 7'd9, 2'd0);

        misses_before = dut.misses;
        expect_word(a_tag1);
        expect_word(a_tag2);
        expect_word(a_tag3);
        expect_word(a_tag4);
        expect_word(a_tag5);
        expect_misses_delta("test3: 5 aliasing tags", misses_before, 5);
        $display("[%8t ns] test3 (5 fills) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* The four most recently filled (tag2..tag5) must still hit. */
        misses_before = dut.misses;
        expect_word(a_tag2);
        expect_word(a_tag3);
        expect_word(a_tag4);
        expect_word(a_tag5);
        expect_misses_delta("test3: 4 most-recent tags still resident", misses_before, 0);
        $display("[%8t ns] test3 (associativity) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* Bonus: tag1, the oldest, should have been evicted by round-robin. */
        misses_before = dut.misses;
        expect_word(a_tag1);
        expect_misses_delta("test3: oldest tag was evicted (bonus)", misses_before, 1);
        $display("[%8t ns] test3 (bonus: eviction) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* ---- 4. two interleaved streams in one set stay resident ---- */
        a_text   = mk_addr(10'd200, 7'd20, 2'd0);
        a_rodata = mk_addr(10'd300, 7'd20, 2'd0);

        misses_before = dut.misses;
        /* Prime both lines -- each read fills all 4 words of its line. */
        expect_word(mk_addr(10'd200, 7'd20, 2'd0));
        expect_word(mk_addr(10'd300, 7'd20, 2'd0));
        expect_misses_delta("test4: prime two lines", misses_before, 2);

        misses_before = dut.misses;
        for (i = 0; i < 20; i = i + 1) begin
            expect_word(mk_addr(10'd200, 7'd20, 2'd0));
            expect_word(mk_addr(10'd200, 7'd20, 2'd1));
            expect_word(mk_addr(10'd200, 7'd20, 2'd2));
            expect_word(mk_addr(10'd200, 7'd20, 2'd3));
            expect_word(mk_addr(10'd300, 7'd20, 2'd0));
            expect_word(mk_addr(10'd300, 7'd20, 2'd1));
            expect_word(mk_addr(10'd300, 7'd20, 2'd2));
            expect_word(mk_addr(10'd300, 7'd20, 2'd3));
        end
        expect_misses_delta("test4: 160 interleaved accesses, no thrashing", misses_before, 0);
        $display("[%8t ns] test4 (interleaved streams) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

        /* ---- 5. reset clears all valid bits ---- */
        /* Confirm the test1 address still hits before reset. */
        misses_before = dut.misses;
        expect_word(mk_addr(10'd1, 7'd5, 2'd0));
        expect_misses_delta("test5: pre-reset sanity hit", misses_before, 0);

        do_reset;
        $display("[%8t ns] reset pulsed again", $time);

        checks = checks + 1;
        if (dut.misses !== 32'd0 || dut.hits !== 32'd0) begin
            $display("  FAIL: test5 -- hits/misses counters not cleared by reset (misses=%0d hits=%0d)",
                      dut.misses, dut.hits);
            errors = errors + 1;
        end

        misses_before = dut.misses;
        expect_word(mk_addr(10'd1, 7'd5, 2'd0));
        expect_misses_delta("test5: post-reset re-miss", misses_before, 1);
        $display("[%8t ns] test5 (reset clears valid bits) done: misses=%0d hits=%0d",
                  $time, dut.misses, dut.hits);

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
 * Trivial behavioural stand-in for spimemio, for this testbench only.
 *
 * Returns sp_rdata = {11'b0, sp_addr} once a request has "landed" --
 * every word is self-identifying, so the testbench can check correctness
 * without a real flash image. Models the same combinational-ready shape
 * as the real spimemio (ready = valid && addr==rd_addr && rd_valid) and
 * the same rd_addr+4 fast path (5 cycles vs. 20 for anything else), so
 * a 4-word line fill actually looks like one slow word followed by three
 * fast ones, and the fill FSM's handshake is genuinely exercised rather
 * than trivially satisfied.
 * ---------------------------------------------------------------------
 */
module spimemio_stub (
    input             clk,
    input             resetn,
    input             sp_valid,
    output            sp_ready,
    input      [20:0] sp_addr,
    output     [31:0] sp_rdata
);

    localparam integer LATENCY_COLD = 20;
    localparam integer LATENCY_FAST = 5;

    localparam S_IDLE = 1'b0, S_WAIT = 1'b1;

    reg        mstate;
    reg [20:0] rd_addr;
    reg        rd_valid;
    reg [20:0] wait_addr;
    integer    wait_cnt;

    /* Sequential-access fast path, same idea as spimemio's rd_addr+4 check:
     * evaluated against the previously completed address, before it is
     * overwritten below. */
    wire fast_path = rd_valid && (sp_addr == rd_addr + 21'd4);

    assign sp_ready = sp_valid && rd_valid && (sp_addr == rd_addr);
    assign sp_rdata = {11'b0, rd_addr};

    always @(posedge clk) begin
        if (!resetn) begin
            mstate   <= S_IDLE;
            rd_valid <= 1'b0;
        end else begin
            case (mstate)
                S_IDLE: begin
                    if (sp_valid && !(rd_valid && sp_addr == rd_addr)) begin
                        wait_addr <= sp_addr;
                        wait_cnt  <= fast_path ? (LATENCY_FAST - 1) : (LATENCY_COLD - 1);
                        rd_valid  <= 1'b0;
                        mstate    <= S_WAIT;
                    end
                end

                S_WAIT: begin
                    if (wait_cnt == 0) begin
                        rd_addr  <= wait_addr;
                        rd_valid <= 1'b1;
                        mstate   <= S_IDLE;
                    end else begin
                        wait_cnt <= wait_cnt - 1;
                    end
                end

                default: mstate <= S_IDLE;
            endcase
        end
    end

endmodule
