/* Standalone test for rtl/soc/ipc.v and rtl/bus/arb2.v: two bus-functional masters
 * (bfm, below), standing in for the two tiles' ext_* ports, drive the IPC
 * block through its 2:1 arbiter exactly as rtl/soc/soc.v connects them -- no
 * soc.v, no CPU, no firmware build. A second arb2 in front of a stalling
 * slave model (slow_slave, below) checks the arbiter on the case the IPC
 * block never produces, an access that waits for many cycles.
 *
 * Each master's err is ipc's err taken with that master's own ready, the
 * same qualification rtl/soc/soc.v uses for tN_ext_unmapped.
 *
 * The bfm can raise valid again in the cycle after its handshake (back to
 * back), which picorv32 never does (it always leaves one idle cycle); the
 * arbiter is meant not to rely on that gap, so the harder case is the one
 * tested.
 *
 * Exercises:
 *   1. CORE_ID answers 0 / 1 to the master asking
 *   2. locks: acquire, already-held (by the other core and by the owner
 *      itself), LOCK_STATUS / LOCK_OWNER, release by the non-owner and of a
 *      free lock (refused, LOCK_ERR set, lock unchanged), LOCK_ERR W1C
 *   3. lock contention: both masters hammer acquire / non-atomic increment
 *      of a shared counter / release; the critical sections never overlap
 *      and the final count is exact
 *   4. FIFOs, both directions: empty / full flags and RX_LVL, a push while
 *      full (dropped, sticky TX_OVF), a pop while empty (reads 0, sticky
 *      RX_UDF), W1C of both, data order across the pointer wrap, IRQ 6
 *      gated by FIFO_IE, rising with data and falling when drained
 *   5. doorbell: DB_SET into the other core's DB_PEND only, W1C clears only
 *      the written bits, IRQ 7 = |(DB_PEND & DB_IE) rising and falling, a
 *      set and a clear issued in the same cycle by the two masters (the
 *      arbiter orders them; the result matches the order, and a set of a
 *      bit not being cleared is never lost), clear-what-you-read keeps a
 *      bit rung in between
 *   6. core0-only rule: core 1's writes to CORE1_ENTRY, CORE1_RUN, IRQ_ROUTE,
 *      ACCESS[d], ACCESS_LOCK are refused (err) and change nothing, its
 *      reads are allowed; core 0's write to C1_STATUS is refused; undecoded
 *      offsets are refused for both; ACCESS / IRQ_ROUTE reset values,
 *      writes, and freezing by ACCESS_LOCK (ignored, no err)
 *   7. CORE1_RUN: C1_STATUS.started written by core 1, reads 0 while held;
 *      stopping core 1 releases its locks and clears its RX FIFO, DB_PEND
 *      and enables, keeps core 0's RX FIFO; words and doorbells queued for
 *      core 1 while it is held survive until it runs; core 1's accesses
 *      while held have no effect
 *   7b. stopping a busy core 1 (c1_idle low): the stop is pending, reads
 *      STOPPING, changes nothing until core 1 is idle, can be withdrawn by
 *      CORE1_RUN <- 1, then clears core 1 as test 7 does
 *   8. arbiter with a stalling slave: no switch in the middle of a
 *      transaction, every ready and every read word goes to the master that
 *      started the access, a lone request reaches the slave in the cycle it
 *      is raised, and neither master waits for more than one transaction of
 *      the other (round robin under back-to-back requests from both)
 *   9. gpio behind its own arb2 (the LED block as rtl/soc/soc.v wires it):
 *      OUT_SET / OUT_CLR / OUT_XOR from the two masters in the same cycle,
 *      on different bits, lose neither change, in any pairing, and a long
 *      run of paired XORs ends with the exact parity on both halves
 */

`timescale 1ns / 1ps

module tb_ipc;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 20_000_000;
    localparam integer N_INC      = 300;   /* increments per master in test 3 */
    localparam integer N_SLOW     = 200;   /* accesses per master in test 8 */
    localparam integer MAX_SPINS  = 20000; /* per master in test 3: beyond this the lock is stuck */

    /* register offsets, rtl/soc/ipc.v */
    localparam [11:0] CORE_ID     = 12'h000;
    localparam [11:0] LOCK0       = 12'h100;
    localparam [11:0] LOCK_STATUS = 12'h140;
    localparam [11:0] LOCK_OWNER  = 12'h144;
    localparam [11:0] LOCK_ERR    = 12'h148;
    localparam [11:0] FIFO_ST     = 12'h200;
    localparam [11:0] FIFO_WR     = 12'h204;
    localparam [11:0] FIFO_RD     = 12'h208;
    localparam [11:0] FIFO_IE     = 12'h20C;
    localparam [11:0] DB_SET      = 12'h300;
    localparam [11:0] DB_PEND     = 12'h304;
    localparam [11:0] DB_IE       = 12'h308;
    localparam [11:0] C1_ENTRY    = 12'h400;
    localparam [11:0] C1_RUN      = 12'h404;
    localparam [11:0] C1_STATUS   = 12'h408;
    localparam [11:0] IRQ_ROUTE   = 12'h500;
    localparam [11:0] ACCESS0     = 12'h600;
    localparam [11:0] ACCESS_LOCK = 12'h680;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT 1: arb2 + ipc ---------------- */

    wire        v0, v1, r0, r1;
    wire [11:0] a0, a1;
    wire [31:0] d0, d1;
    wire [ 3:0] s0, s1;

    wire        ipc_valid, ipc_master, ipc_ready, ipc_err;
    wire [11:0] ipc_addr;
    wire [31:0] ipc_wdata, ipc_rdata;
    wire [ 3:0] ipc_wstrb;

    wire        core1_run, core1_stopping;
    reg         c1_idle = 1'b1;   /* rtl/soc/soc.v's "core 1 has no unfinished shared-slave transaction"; a test drops it to model a busy core 1 */
    wire [31:0] core1_entry;
    wire [ 1:0] irq_fifo, irq_db;
    wire [ 3:0] irq_route;
    wire [19:0] access;
    wire        access_lock;

    arb2 #(.AW(12)) arb (
        .clk (clk), .resetn (resetn),
        .m0_valid (v0), .m0_ready (r0), .m0_addr (a0), .m0_wdata (d0), .m0_wstrb (s0),
        .m1_valid (v1), .m1_ready (r1), .m1_addr (a1), .m1_wdata (d1), .m1_wstrb (s1),
        .s_valid (ipc_valid), .s_ready (ipc_ready), .s_addr (ipc_addr),
        .s_wdata (ipc_wdata), .s_wstrb (ipc_wstrb), .s_master (ipc_master)
    );

    ipc #(.N_DEV(10)) dut (
        .clk (clk), .resetn (resetn),
        .valid (ipc_valid), .master (ipc_master), .addr (ipc_addr),
        .wdata (ipc_wdata), .wstrb (ipc_wstrb),
        .ready (ipc_ready), .rdata (ipc_rdata), .err (ipc_err),
        .core1_run (core1_run), .core1_stopping (core1_stopping), .c1_idle (c1_idle),
        .core1_entry (core1_entry),
        .irq_fifo (irq_fifo), .irq_db (irq_db),
        .irq_route (irq_route), .access (access), .access_lock (access_lock)
    );

    bfm m0 (.clk (clk), .valid (v0), .addr (a0), .wdata (d0), .wstrb (s0),
            .ready (r0), .rdata (ipc_rdata), .err (ipc_err && r0));
    bfm m1 (.clk (clk), .valid (v1), .addr (a1), .wdata (d1), .wstrb (s1),
            .ready (r1), .rdata (ipc_rdata), .err (ipc_err && r1));

    /* ---------------- DUT 2: arb2 + a stalling slave ---------------- */

    wire        sv0, sv1, sr0, sr1;
    wire [11:0] sa0, sa1;
    wire [31:0] sd0, sd1;
    wire [ 3:0] ss0, ss1;

    wire        slow_valid, slow_master, slow_ready;
    wire [11:0] slow_addr;
    wire [31:0] slow_wdata, slow_rdata;
    wire [ 3:0] slow_wstrb;

    arb2 #(.AW(12)) sarb (
        .clk (clk), .resetn (resetn),
        .m0_valid (sv0), .m0_ready (sr0), .m0_addr (sa0), .m0_wdata (sd0), .m0_wstrb (ss0),
        .m1_valid (sv1), .m1_ready (sr1), .m1_addr (sa1), .m1_wdata (sd1), .m1_wstrb (ss1),
        .s_valid (slow_valid), .s_ready (slow_ready), .s_addr (slow_addr),
        .s_wdata (slow_wdata), .s_wstrb (slow_wstrb), .s_master (slow_master)
    );

    slow_slave slow (
        .clk (clk), .resetn (resetn),
        .valid (slow_valid), .master (slow_master), .addr (slow_addr),
        .ready (slow_ready), .rdata (slow_rdata)
    );

    bfm q0 (.clk (clk), .valid (sv0), .addr (sa0), .wdata (sd0), .wstrb (ss0),
            .ready (sr0), .rdata (slow_rdata), .err (1'b0));
    bfm q1 (.clk (clk), .valid (sv1), .addr (sa1), .wdata (sd1), .wstrb (ss1),
            .ready (sr1), .rdata (slow_rdata), .err (1'b0));

    /* ---------------- DUT 3: arb2 + gpio (the LED block) ---------------- */

    wire        gv0, gv1, gr0, gr1;
    wire [11:0] ga0, ga1;
    wire [31:0] gd0, gd1;
    wire [ 3:0] gs0, gs1;

    wire        led_valid, led_master;
    wire [11:0] led_addr;
    wire [31:0] led_wdata, led_rdata;
    wire [ 3:0] led_wstrb;
    wire [15:0] led_pins;

    arb2 #(.AW(12)) garb (
        .clk (clk), .resetn (resetn),
        .m0_valid (gv0), .m0_ready (gr0), .m0_addr (ga0), .m0_wdata (gd0), .m0_wstrb (gs0),
        .m1_valid (gv1), .m1_ready (gr1), .m1_addr (ga1), .m1_wdata (gd1), .m1_wstrb (gs1),
        .s_valid (led_valid), .s_ready (1'b1), .s_addr (led_addr),
        .s_wdata (led_wdata), .s_wstrb (led_wstrb), .s_master (led_master)
    );

    wire [15:0] led_oe;
    gpio #(.WIDTH(16), .OE_MASK(32'hFFFF), .DIR_RESET(32'hFFFF), .DEBOUNCE_CYCLES(0)) led (
        .clk (clk), .resetn (resetn),
        .sel (led_valid), .addr (led_addr[5:0]), .wstrb (led_wstrb),
        .wdata (led_wdata), .rdata (led_rdata),
        .pins_o (led_pins), .pins_oe (led_oe), .pins_i (led_pins), .irq ()
    );

    bfm g0 (.clk (clk), .valid (gv0), .addr (ga0), .wdata (gd0), .wstrb (gs0),
            .ready (gr0), .rdata (led_rdata), .err (1'b0));
    bfm g1 (.clk (clk), .valid (gv1), .addr (ga1), .wdata (gd1), .wstrb (gs1),
            .ready (gr1), .rdata (led_rdata), .err (1'b0));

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

    /* Read helpers: value of the last access. */
    `define R0 m0.last_rdata
    `define R1 m1.last_rdata
    `define E0 m0.last_err
    `define E1 m1.last_err

    /* ---------------- IPC arbiter monitor (always on) ---------------- */

    /* One IPC access per cycle by construction; record the order in which
     * the block served the two masters' accesses, for the doorbell race. */
    reg [7:0] served [0:7];
    integer   n_served = 0;
    always @(posedge clk)
        if (ipc_valid && ipc_ready && n_served < 8) begin
            served[n_served] = {7'b0, ipc_master};
            n_served = n_served + 1;
        end

    /* ---------------- tasks ---------------- */

    integer i, j, k;
    reg [31:0] w;

    /* FIFO test in one direction: `dir` 0 = core 0 -> core 1, 1 = core 1 -> core 0. */
    task tx_write;   input integer dir; input [31:0] v;
        begin if (dir == 0) m0.write(FIFO_WR, v); else m1.write(FIFO_WR, v); end endtask
    reg [31:0] tv, rv;   /* last value read by the TX side / the RX side */
    task tx_read;    input integer dir; input [11:0] a;
        begin if (dir == 0) begin m0.read(a); tv = `R0; end else begin m1.read(a); tv = `R1; end end endtask
    task rx_read;    input integer dir; input [11:0] a;
        begin if (dir == 0) begin m1.read(a); rv = `R1; end else begin m0.read(a); rv = `R0; end end endtask
    task rx_write;   input integer dir; input [11:0] a; input [31:0] v;
        begin if (dir == 0) m1.write(a, v); else m0.write(a, v); end endtask
    function rx_irq;      input integer dir; begin rx_irq = dir == 0 ? irq_fifo[1] : irq_fifo[0]; end endfunction

    function [31:0] pattern; input integer dir; input integer n;
        begin pattern = {dir[3:0], 4'hA, n[7:0], ~n[15:0]}; end endfunction

    integer rd_n;   /* words popped so far in fifo_test */

    task fifo_test;
        input integer dir;
        integer n;
        begin
            rd_n = 0;
            rx_read(dir, FIFO_ST);
            check(rv == 32'h0000_0002, "fifo: RX side starts empty (RX_VLD 0, TX_RDY 1, level 0)");
            tx_read(dir, FIFO_ST);
            check(tv[1] == 1'b1, "fifo: TX side sees TX_RDY");
            check(!rx_irq(dir), "fifo: no IRQ 6 while empty");

            /* fill: level tracks every push */
            for (n = 0; n < 32; n = n + 1) begin
                tx_write(dir, pattern(dir, n));
                rx_read(dir, FIFO_ST);
                check(rv[13:8] == n + 1, "fifo: RX_LVL counts each push");
                check(rv[0] == 1'b1, "fifo: RX_VLD once data is in");
            end
            tx_read(dir, FIFO_ST);
            check(tv[1] == 1'b0, "fifo: TX_RDY low when the other RX is full");
            check(tv[2] == 1'b0, "fifo: no TX_OVF before overflowing");
            check(!rx_irq(dir), "fifo: IRQ 6 stays low with FIFO_IE clear");

            /* overflow: dropped, sticky TX_OVF on the pusher only */
            tx_write(dir, 32'hDEAD_BEEF);
            tx_read(dir, FIFO_ST);
            check(tv[2] == 1'b1, "fifo: push while full sets TX_OVF");
            rx_read(dir, FIFO_ST);
            check(rv[13:8] == 32, "fifo: push while full is dropped (level stays 32)");
            check(rv[2] == 1'b0, "fifo: TX_OVF is the pusher's, not the receiver's");
            tx_read(dir, FIFO_ST);
            check(tv[2] == 1'b1, "fifo: TX_OVF is sticky");

            /* IRQ 6 follows FIFO_IE */
            rx_write(dir, FIFO_IE, 32'h1);
            @(negedge clk);
            check(rx_irq(dir), "fifo: IRQ 6 rises when FIFO_IE is set with data waiting");

            /* drain half, refill across the wrap, drain all: order kept */
            for (n = 0; n < 16; n = n + 1) begin
                rx_read(dir, FIFO_RD);
                check(rv == pattern(dir, rd_n), "fifo: words come out in order");
                rd_n = rd_n + 1;
            end
            for (n = 32; n < 48; n = n + 1)
                tx_write(dir, pattern(dir, n));
            rx_read(dir, FIFO_ST);
            check(rv[13:8] == 32, "fifo: full again after the refill across the wrap");
            for (n = 0; n < 32; n = n + 1) begin
                check(rx_irq(dir), "fifo: IRQ 6 high while data is waiting");
                rx_read(dir, FIFO_RD);
                check(rv == pattern(dir, rd_n), "fifo: words come out in order across the wrap");
                rd_n = rd_n + 1;
            end
            @(negedge clk);
            check(!rx_irq(dir), "fifo: IRQ 6 falls when the FIFO is drained");
            rx_read(dir, FIFO_ST);
            check(rv[13:8] == 0 && rv[0] == 1'b0, "fifo: empty after draining");
            check(rv[3] == 1'b0, "fifo: no RX_UDF before underflowing");

            /* underflow: reads 0, sticky RX_UDF on the popper */
            rx_read(dir, FIFO_RD);
            check(rv == 32'h0, "fifo: pop while empty reads 0");
            rx_read(dir, FIFO_ST);
            check(rv[3] == 1'b1, "fifo: pop while empty sets RX_UDF");
            tx_read(dir, FIFO_ST);
            check(tv[3] == 1'b0, "fifo: RX_UDF is the popper's only");

            /* W1C: each sticky bit cleared by its own owner, one at a time */
            tx_write(dir, 32'h0);           /* not a W1C: a push, to see IRQ rise from empty */
            @(negedge clk);
            check(rx_irq(dir), "fifo: IRQ 6 rises on a push into an empty FIFO");
            rx_read(dir, FIFO_RD);
            tx_read(dir, FIFO_ST);           /* reads TX_OVF */
            check(tv[2] == 1'b1, "fifo: TX_OVF still set before its W1C");
            if (dir == 0) m0.write(FIFO_ST, 32'h4); else m1.write(FIFO_ST, 32'h4);
            tx_read(dir, FIFO_ST);
            check(tv[2] == 1'b0, "fifo: TX_OVF cleared by W1C");
            rx_write(dir, FIFO_ST, 32'h0);
            rx_read(dir, FIFO_ST);
            check(rv[3] == 1'b1, "fifo: writing 0 leaves RX_UDF set");
            rx_write(dir, FIFO_ST, 32'h8);
            rx_read(dir, FIFO_ST);
            check(rv[3] == 1'b0, "fifo: RX_UDF cleared by W1C");
            rx_write(dir, FIFO_IE, 32'h0);
        end
    endtask

    /* ---------------- test 3: lock contention ---------------- */

    integer shared_cnt = 0;   /* the "shared variable", read-modify-written non-atomically */
    integer in_cs      = 0;   /* masters inside the critical section right now */
    integer max_in_cs  = 0;
    integer rel_errs   = 0;
    integer spins0 = 0, spins1 = 0;
    integer seed = 32'h1234_5678;

    /* One master's side of the contention test: N_INC times, spin on
     * LOCK[0] until acquired, increment shared_cnt non-atomically (read,
     * wait a few cycles, write back -- a lost update if the other master
     * got in meanwhile), release. Gives up after MAX_SPINS failed tries in
     * total, so a lock that is never released fails the test instead of
     * hanging it. */
    task automatic hammer;
        input integer m;
        integer it, tmp, got, spins;
        begin
            spins = 0;
            for (it = 0; it < N_INC; it = it + 1) begin
                got = 0;
                while (!got && spins < MAX_SPINS) begin
                    if (m == 0) begin m0.read(LOCK0); got = `R0[0]; end
                    else        begin m1.read(LOCK0); got = `R1[0]; end
                    if (!got) spins = spins + 1;
                end
                if (got) begin
                    in_cs = in_cs + 1;
                    if (in_cs > max_in_cs) max_in_cs = in_cs;
                    tmp = shared_cnt;
                    repeat ({$random(seed)} % 4) @(negedge clk);
                    shared_cnt = tmp + 1;
                    in_cs = in_cs - 1;
                    if (m == 0) begin m0.write(LOCK0, 32'h0); if (`E0) rel_errs = rel_errs + 1; end
                    else        begin m1.write(LOCK0, 32'h0); if (`E1) rel_errs = rel_errs + 1; end
                    repeat ({$random(seed)} % 3) @(negedge clk);
                end else
                    it = N_INC;   /* stuck: reported after the join */
            end
            if (m == 0) spins0 = spins; else spins1 = spins;
        end
    endtask

    /* ---------------- test 8: arbiter monitors ---------------- */

    /* A lone request (only one master asking, the slave not locked to the
     * other) must reach the slave in the cycle it is raised. */
    integer lone_delays = 0;
    always @(posedge clk)
        if (resetn && (sv0 ^ sv1) && !sarb.locked && !slow_valid)
            lone_delays = lone_delays + 1;

    /* Fairness: while a master waits (valid, not served), count the other
     * master's completed accesses; round robin allows one at most. */
    integer wait_other0 = 0, wait_other1 = 0, max_wait_other = 0;
    integer done_q0 = 0, done_q1 = 0;
    always @(posedge clk) begin
        if (sr0) begin done_q0 = done_q0 + 1; wait_other0 = 0; end
        if (sr1) begin done_q1 = done_q1 + 1; wait_other1 = 0; end
        if (!sv0) wait_other0 = 0;
        if (!sv1) wait_other1 = 0;
        if (sr1 && sv0) wait_other0 = wait_other0 + 1;
        if (sr0 && sv1) wait_other1 = wait_other1 + 1;
        if (wait_other0 > max_wait_other) max_wait_other = wait_other0;
        if (wait_other1 > max_wait_other) max_wait_other = wait_other1;
    end

    integer bad_q0 = 0, bad_q1 = 0;

    task slow0;
        integer n;
        reg [11:0] a;
        begin
            for (n = 0; n < N_SLOW; n = n + 1) begin
                a = {n[7:0], 4'h0} | ({$random(seed)} % 16);   /* low nibble = wait states */
                q0.read(a);
                if (q0.last_rdata !== {19'b0, 1'b0, a}) bad_q0 = bad_q0 + 1;
            end
        end
    endtask

    task slow1;
        integer n;
        reg [11:0] a;
        begin
            for (n = 0; n < N_SLOW; n = n + 1) begin
                a = {n[7:0], 4'h0} | ({$random(seed)} % 16);
                q1.read(a);
                if (q1.last_rdata !== {19'b0, 1'b1, a}) bad_q1 = bad_q1 + 1;
            end
        end
    endtask

    /* ---------------- stimulus ---------------- */

    integer first, second;

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_ipc.vcd");
            $dumpvars(0, tb_ipc);
        end

        repeat (5) @(posedge clk);
        @(negedge clk);
        resetn = 1'b1;

        /* core 1 must be running for its accesses to take effect (test 7
         * checks the held case); core 0 starts it, as ipc_setup will. */
        check(core1_run == 1'b0, "reset: CORE1_RUN is 0");
        m0.write(C1_RUN, 32'h1);
        check(!`E0 && core1_run == 1'b1, "core 0 sets CORE1_RUN");

        /* ---- 1. CORE_ID ---- */
        m0.read(CORE_ID);
        check(`R0 == 32'd0 && !`E0, "test1: core 0 reads CORE_ID 0");
        m1.read(CORE_ID);
        check(`R1 == 32'd1 && !`E1, "test1: core 1 reads CORE_ID 1");
        fork
            m0.read(CORE_ID);
            m1.read(CORE_ID);
        join
        check(`R0 == 32'd0 && `R1 == 32'd1, "test1: CORE_ID right for both when asked in the same cycle");
        $display("[%8t ns] test1 (CORE_ID) done", $time);

        /* ---- 2. lock semantics ---- */
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0, "test2: all locks free after reset");
        m0.read(LOCK0 + 4 * 5);
        check(`R0 == 32'h1, "test2: core 0 acquires lock 5");
        m1.read(LOCK0 + 4 * 5);
        check(`R1 == 32'h0, "test2: core 1 cannot acquire lock 5 held by core 0");
        m0.read(LOCK0 + 4 * 5);
        check(`R0 == 32'h0, "test2: core 0 re-reading its own lock 5 gets 0 (not recursive)");
        m1.read(LOCK_STATUS);
        check(`R1 == 32'h0020, "test2: LOCK_STATUS shows lock 5 held");
        m1.read(LOCK_OWNER);
        check(`R1 == 32'h0000, "test2: LOCK_OWNER shows core 0 for lock 5");
        m1.write(LOCK0 + 4 * 5, 32'h0);
        check(!`E1, "test2: a refused release is not a bus error");
        m1.read(LOCK_ERR);
        check(`R1 == 32'h0020, "test2: release by the non-owner sets LOCK_ERR[5]");
        m1.read(LOCK_STATUS);
        check(`R1 == 32'h0020, "test2: release by the non-owner leaves lock 5 held");
        m0.write(LOCK0 + 4 * 5, 32'h0);
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0, "test2: release by the owner frees lock 5");
        m0.read(LOCK_ERR);
        check(`R0 == 32'h0020, "test2: owner's release does not touch LOCK_ERR");
        m0.write(LOCK_ERR, 32'h0001);
        m0.read(LOCK_ERR);
        check(`R0 == 32'h0020, "test2: LOCK_ERR W1C of another bit leaves bit 5");
        m0.write(LOCK_ERR, 32'h0020);
        m0.read(LOCK_ERR);
        check(`R0 == 32'h0, "test2: LOCK_ERR W1C clears bit 5");
        m1.read(LOCK0 + 4 * 15);
        check(`R1 == 32'h1, "test2: core 1 acquires lock 15");
        m0.read(LOCK_OWNER);
        check(`R0 == 32'h8000, "test2: LOCK_OWNER shows core 1 for lock 15");
        m1.write(LOCK0 + 4 * 15, 32'h0);
        m0.write(LOCK0 + 4 * 3, 32'h0);
        m0.read(LOCK_ERR);
        check(`R0 == 32'h0008, "test2: releasing a free lock sets LOCK_ERR[3]");
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0, "test2: all locks free again");
        m0.write(LOCK_ERR, 32'hFFFF);
        $display("[%8t ns] test2 (lock semantics) done", $time);

        /* ---- 3. lock contention ---- */
        fork
            hammer(0);
            hammer(1);
        join
        check(shared_cnt == 2 * N_INC, "test3: shared counter is exact after both masters' increments");
        check(max_in_cs == 1, "test3: the critical sections never overlapped");
        check(rel_errs == 0, "test3: no release was refused");
        check(spins0 > 0 && spins1 > 0, "test3: both masters actually found the lock taken");
        check(spins0 < MAX_SPINS && spins1 < MAX_SPINS, "test3: neither master spun forever (lock stuck or starved)");
        m0.read(LOCK_ERR);
        check(`R0 == 32'h0, "test3: LOCK_ERR clear after contention");
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0, "test3: lock free at the end");
        $display("[%8t ns] test3 (contention) done: count=%0d spins0=%0d spins1=%0d",
                 $time, shared_cnt, spins0, spins1);

        /* ---- 4. FIFOs ---- */
        fifo_test(0);
        fifo_test(1);
        /* both at once: each core sends to the other in the same cycles */
        fork
            for (k = 0; k < 8; k = k + 1) m0.write(FIFO_WR, 32'h0100 + k);
            for (j = 0; j < 8; j = j + 1) m1.write(FIFO_WR, 32'h1100 + j);
        join
        for (k = 0; k < 8; k = k + 1) begin
            m1.read(FIFO_RD);
            check(`R1 == 32'h0100 + k, "test4: core 1 receives core 0's words in order (concurrent)");
            m0.read(FIFO_RD);
            check(`R0 == 32'h1100 + k, "test4: core 0 receives core 1's words in order (concurrent)");
        end
        $display("[%8t ns] test4 (FIFOs) done", $time);

        /* ---- 5. doorbell ---- */
        m0.write(DB_SET, 32'h0000_0005);
        m1.read(DB_PEND);
        check(`R1 == 32'h5, "test5: DB_SET by core 0 lands in core 1's DB_PEND");
        m0.read(DB_PEND);
        check(`R0 == 32'h0, "test5: and not in core 0's own");
        check(irq_db == 2'b00, "test5: no IRQ 7 with DB_IE clear");
        m1.write(DB_IE, 32'h0000_0004);
        @(negedge clk);
        check(irq_db == 2'b10, "test5: IRQ 7 rises for core 1 when DB_IE covers a pending bit");
        m1.write(DB_PEND, 32'h0000_0004);
        m1.read(DB_PEND);
        check(`R1 == 32'h1, "test5: W1C clears only the written bit");
        check(irq_db == 2'b00, "test5: IRQ 7 falls when the enabled bit is cleared");
        m1.write(DB_SET, 32'h8000_0000);
        m0.write(DB_IE, 32'h8000_0000);
        @(negedge clk);
        check(irq_db == 2'b01, "test5: core 1 rings core 0, IRQ 7 for core 0");
        m0.write(DB_PEND, 32'h8000_0000);
        @(negedge clk);
        check(irq_db == 2'b00, "test5: core 0 clears it, IRQ 7 falls");
        m1.write(DB_PEND, 32'hFFFF_FFFF);

        /* clear what you read: a bit rung between the read and the clear survives */
        m0.write(DB_SET, 32'h4);
        m1.read(DB_PEND);
        w = `R1;
        m0.write(DB_SET, 32'h6);
        m1.write(DB_PEND, w);
        m1.read(DB_PEND);
        check(w == 32'h4 && `R1 == 32'h2, "test5: clearing what was read keeps a bit rung in between");
        m1.write(DB_PEND, 32'hFFFF_FFFF);

        /* same-cycle set (core 0) and clear (core 1): the arbiter orders
         * them; bit 3 (not cleared) always survives, bit 0 survives iff the
         * set was served after the clear. Twice, so both orders occur. */
        for (i = 0; i < 2; i = i + 1) begin
            m0.write(DB_SET, 32'h1);
            if (i == 1) m1.read(CORE_ID);   /* core 1 served last: core 0 must win this race */
            n_served = 0;
            fork
                m0.write(DB_SET, 32'h9);
                m1.write(DB_PEND, 32'h1);
            join
            first = served[0]; second = served[1];
            m1.read(DB_PEND);
            check(`R1[3] == 1'b1, "test5: a set racing a clear of another bit is not lost");
            check(`R1[0] == (first == 1), "test5: same-cycle set/clear of one bit resolves in arbiter order");
            check(first != second, "test5: both racing accesses served, one per cycle");
            if (i == 0) j = first; else check(first != j, "test5: round robin gave the race to the other master the second time");
            m1.write(DB_PEND, 32'hFFFF_FFFF);
        end
        m1.write(DB_IE, 32'h0);
        m0.write(DB_IE, 32'h0);
        $display("[%8t ns] test5 (doorbell) done", $time);

        /* ---- 6. core0-only rule, ACCESS / IRQ_ROUTE ---- */
        m0.write(C1_ENTRY, 32'h0800_2000);
        check(!`E0, "test6: core 0 writes CORE1_ENTRY");
        m1.write(C1_ENTRY, 32'h1234_5678);
        check(`E1, "test6: core 1 writing CORE1_ENTRY is refused (err)");
        check(core1_entry == 32'h0800_2000, "test6: and CORE1_ENTRY is unchanged");
        m1.read(C1_ENTRY);
        check(!`E1 && `R1 == 32'h0800_2000, "test6: core 1 may read CORE1_ENTRY");
        m1.write(C1_RUN, 32'h0);
        check(`E1 && core1_run == 1'b1, "test6: core 1 cannot stop itself through CORE1_RUN (refused)");
        m1.read(C1_RUN);
        check(!`E1 && `R1 == 32'h1, "test6: core 1 may read CORE1_RUN");
        m0.read(IRQ_ROUTE);
        check(`R0 == 32'h5 && irq_route == 4'h5, "test6: IRQ_ROUTE resets to switch/button -> core 0");
        m0.read(ACCESS0 + 4 * 9);
        check(`R0 == 32'h1 && access == {10{2'b01}}, "test6: every ACCESS[d] resets to core 0 only");
        m1.write(IRQ_ROUTE, 32'hA);
        check(`E1 && irq_route == 4'h5, "test6: core 1 writing IRQ_ROUTE is refused");
        m1.write(ACCESS0 + 4 * 2, 32'h2);
        check(`E1 && access[5:4] == 2'b01, "test6: core 1 writing ACCESS is refused");
        m1.write(ACCESS_LOCK, 32'h1);
        check(`E1 && !access_lock, "test6: core 1 writing ACCESS_LOCK is refused");
        m0.write(C1_STATUS, 32'h1);
        check(`E0, "test6: core 0 writing C1_STATUS is refused");
        m0.read(C1_STATUS);
        check(!`E0 && `R0 == 32'h0, "test6: and C1_STATUS is unchanged");
        m0.read(12'h00C);
        check(`E0 && `R0 == 32'h0, "test6: an undecoded offset is refused for core 0 and reads 0");
        m1.write(12'h14C, 32'h1);
        check(`E1, "test6: an undecoded offset is refused for core 1");
        m0.read(12'hFFC);
        check(`E0, "test6: the top of the window is refused");
        m0.read(ACCESS0 + 4 * 10);
        check(`E0, "test6: ACCESS[d] past N_DEV is refused");
        m0.write(LOCK_STATUS, 32'hFFFF);
        check(!`E0, "test6: a write to a read-only register is ignored without err");
        m0.read(FIFO_WR);
        check(!`E0 && `R0 == 32'h0, "test6: a write-only register reads 0 without err");
        m0.write(ACCESS0 + 4 * 2, 32'h3);
        m0.write(ACCESS0 + 4 * 7, 32'h2);
        m0.write(IRQ_ROUTE, 32'h9);
        m0.read(ACCESS0 + 4 * 2);
        check(`R0 == 32'h3 && access[5:4] == 2'b11 && access[15:14] == 2'b10, "test6: core 0 writes ACCESS[d]");
        check(irq_route == 4'h9, "test6: core 0 writes IRQ_ROUTE");
        m0.write(ACCESS_LOCK, 32'h1);
        m0.read(ACCESS_LOCK);
        check(`R0 == 32'h1 && access_lock, "test6: ACCESS_LOCK set");
        m0.write(ACCESS0 + 4 * 2, 32'h1);
        check(!`E0 && access[5:4] == 2'b11, "test6: ACCESS frozen after ACCESS_LOCK (ignored, no err)");
        m0.write(IRQ_ROUTE, 32'h5);
        check(!`E0 && irq_route == 4'h9, "test6: IRQ_ROUTE frozen after ACCESS_LOCK");
        m0.write(ACCESS_LOCK, 32'h0);
        check(access_lock, "test6: ACCESS_LOCK is sticky");
        $display("[%8t ns] test6 (core0-only, ACCESS) done", $time);

        /* ---- 7. CORE1_RUN and core 1's state ---- */
        m1.write(C1_STATUS, 32'h1);
        check(!`E1, "test7: core 1 writes C1_STATUS");
        m0.read(C1_STATUS);
        check(`R0 == 32'h1, "test7: core 0 sees C1_STATUS.started");
        m1.read(LOCK0 + 4 * 7);
        check(`R1 == 32'h1, "test7: core 1 holds lock 7");
        m0.read(LOCK0 + 4 * 8);
        check(`R0 == 32'h1, "test7: core 0 holds lock 8");
        for (k = 0; k < 3; k = k + 1) m0.write(FIFO_WR, 32'hC0 + k);   /* for core 1 */
        for (k = 0; k < 2; k = k + 1) m1.write(FIFO_WR, 32'hC1 + k);   /* for core 0 */
        m0.write(DB_SET, 32'h10);
        m1.write(FIFO_IE, 32'h1);
        m1.write(DB_IE, 32'h10);
        @(negedge clk);
        check(irq_fifo[1] && irq_db[1], "test7: core 1's IRQ 6 and 7 are up before the stop");

        m0.write(C1_RUN, 32'h0);
        check(core1_run == 1'b0 && !core1_stopping, "test7: core 0 stops core 1 at once when it is idle");
        @(negedge clk);
        check(irq_fifo[1] == 1'b0 && irq_db[1] == 1'b0, "test7: core 1's IRQs drop when it is stopped");
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0100, "test7: core 1's lock released by the stop, core 0's kept");
        m0.read(C1_STATUS);
        check(`R0 == 32'h0, "test7: C1_STATUS.started reads 0 while core 1 is held");
        m0.read(FIFO_ST);
        check(`R0[13:8] == 2, "test7: core 0's RX FIFO kept across core 1's stop");
        m0.read(FIFO_RD);
        check(`R0 == 32'hC1, "test7: and its words are intact");
        m0.read(FIFO_RD);

        /* core 1 held: its accesses have no effect */
        m1.read(LOCK0 + 4 * 9);
        m1.write(C1_STATUS, 32'h1);
        m1.write(FIFO_WR, 32'hBAD);
        m0.read(LOCK_STATUS);
        check(`R0 == 32'h0100, "test7: a held core 1 cannot take a lock");
        m0.read(C1_STATUS);
        check(`R0 == 32'h0, "test7: a held core 1 cannot set started");
        m0.read(FIFO_ST);
        check(`R0[0] == 1'b0, "test7: a held core 1 cannot push");

        /* queued for core 1 while it is held: survives until it runs */
        m0.write(FIFO_WR, 32'hF00D);
        m0.write(DB_SET, 32'h2);
        m0.write(C1_RUN, 32'h1);
        m1.read(FIFO_ST);
        check(`R1[13:8] == 1, "test7: core 1's RX holds only what was sent while it was held");
        m1.read(FIFO_RD);
        check(`R1 == 32'hF00D, "test7: the word queued while held is delivered");
        m1.read(DB_PEND);
        check(`R1 == 32'h2, "test7: DB_PEND was cleared at the stop, the later ring survives");
        m1.read(FIFO_IE);
        check(`R1 == 32'h0, "test7: core 1's FIFO_IE was reset by the stop");
        m1.read(DB_IE);
        check(`R1 == 32'h0, "test7: core 1's DB_IE was reset by the stop");
        m1.read(C1_STATUS);
        check(`R1 == 32'h0, "test7: started still 0 after the restart until core 1 sets it");
        m1.write(DB_PEND, 32'hFFFF_FFFF);
        m0.write(LOCK0 + 4 * 8, 32'h0);
        $display("[%8t ns] test7 (CORE1_RUN) done", $time);

        /* ---- 7b. stopping a busy core 1 ---- */
        /* c1_idle low models core 1 stalled inside a shared slave: the stop
         * must wait for it, change nothing meanwhile, and then take effect
         * exactly as test 7's immediate one. */
        m0.write(C1_RUN, 32'h1);
        m1.read(LOCK0 + 4 * 5);
        m0.write(FIFO_WR, 32'h77);
        m0.write(DB_SET, 32'h4);
        c1_idle = 1'b0;
        m0.write(C1_RUN, 32'h0);
        check(core1_run == 1'b1 && core1_stopping, "test7b: a stop while core 1 is busy is pending, core 1 still released");
        m0.read(C1_RUN);
        check(`R0 == 32'h2, "test7b: CORE1_RUN reads STOPPING, not running");
        m0.read(LOCK_STATUS);
        check(`R0[5], "test7b: core 1's lock is kept while the stop is pending");
        m1.read(FIFO_ST);
        check(`R1[13:8] == 1, "test7b: core 1's RX FIFO is kept while the stop is pending");
        m1.read(DB_PEND);
        check(`R1 == 32'h4, "test7b: and so is its DB_PEND");
        m0.write(C1_RUN, 32'h1);
        check(core1_run == 1'b1 && !core1_stopping, "test7b: CORE1_RUN <- 1 withdraws the pending stop");
        m0.read(C1_RUN);
        check(`R0 == 32'h1, "test7b: and reads as plainly running");
        m0.write(C1_RUN, 32'h0);
        m0.write(C1_RUN, 32'h0);
        repeat (8) @(posedge clk);
        check(core1_run == 1'b1 && core1_stopping, "test7b: the stop waits for as long as core 1 is busy");
        c1_idle = 1'b1;
        @(posedge clk);       /* the first edge with core 1 idle */
        @(negedge clk);
        check(core1_run == 1'b0 && !core1_stopping, "test7b: the stop takes effect in the first idle cycle");
        @(negedge clk);
        m0.read(C1_RUN);
        check(`R0 == 32'h0, "test7b: CORE1_RUN reads 0 once core 1 is held");
        m0.read(LOCK_STATUS);
        check(`R0[5] == 1'b0, "test7b: core 1's lock is released by the stop");
        m0.write(FIFO_WR, 32'h78);
        m0.write(C1_RUN, 32'h1);
        m1.read(FIFO_ST);
        check(`R1[13:8] == 1, "test7b: the stop cleared core 1's RX FIFO (only the later word is there)");
        m1.read(DB_PEND);
        check(`R1 == 32'h0, "test7b: the stop cleared core 1's DB_PEND");
        m1.read(FIFO_RD);
        $display("[%8t ns] test7b (stopping a busy core 1) done", $time);

        /* ---- 9. gpio: SET / CLR / XOR from both masters ---- */
        g0.write(12'h000, 32'h0000);                       /* OUT = 0 */
        fork
            g0.write(12'h004, 32'h000F);                   /* SET, low half */
            g1.write(12'h004, 32'hF000);                   /* SET, high half, same cycle */
        join
        check(led_pins == 16'hF00F, "test9: two SETs in the same cycle lose neither");
        fork
            g0.write(12'h008, 32'h0003);                   /* CLR bits 0,1 */
            g1.write(12'h008, 32'h3000);                   /* CLR bits 12,13 */
        join
        check(led_pins == 16'hC00C, "test9: two CLRs in the same cycle lose neither");
        fork
            g0.write(12'h00C, 32'h0004);                   /* XOR bit 2 */
            g1.write(12'h004, 32'h0100);                   /* SET bit 8 */
        join
        check(led_pins == 16'hC108, "test9: XOR and SET in the same cycle lose neither");
        fork
            g0.write(12'h008, 32'h0008);                   /* CLR bit 3 */
            g1.write(12'h00C, 32'h8000);                   /* XOR bit 15 */
        join
        check(led_pins == 16'h4100, "test9: CLR and XOR in the same cycle lose neither");
        g0.read(12'h00C);
        check(g0.last_rdata == 32'h4100, "test9: reading an alias returns OUT");
        g0.write(12'h000, 32'h0000);
        fork
            for (i = 0; i < 201; i = i + 1) g0.write(12'h00C, 32'h0001);
            for (j = 0; j < 201; j = j + 1) g1.write(12'h00C, 32'h0100);
        join
        check(led_pins == 16'h0101, "test9: 201 paired XORs per master, no update lost");
        check(g0.max_waits <= 1 && g1.max_waits <= 1, "test9: the masters did not wait more than one access");
        $display("[%8t ns] test9 (gpio aliases through the arbiter) done", $time);

        /* ---- 8. arbiter with a stalling slave ---- */
        q0.read(12'h005);
        check(q0.last_rdata == {20'b0, 12'h005}, "test8: lone master 0 read through a stalling slave");
        check(q0.waits == 5, "test8: a lone access waits only the slave's own wait states");
        q1.read(12'h000);
        check(q1.waits == 0, "test8: a lone zero-wait access completes in its first cycle");
        fork
            slow0;
            slow1;
        join
        check(bad_q0 == 0 && bad_q1 == 0, "test8: every read word went to the master that asked");
        check(slow.switches == 0, "test8: no grant switch in the middle of a stalled transaction");
        check(lone_delays == 0, "test8: a lone request always reached the slave in the same cycle");
        check(max_wait_other <= 1, "test8: no master waited for more than one access of the other");
        check(max_wait_other == 1, "test8: the masters did contend");
        $display("[%8t ns] test8 (arbiter, stalling slave) done: done0=%0d done1=%0d max_wait_other=%0d",
                 $time, done_q0, done_q1, max_wait_other);

        /* The IPC block answers every access in its first granted cycle, so
         * through a fair arbiter a master waits at most the one cycle of the
         * other's access -- over every IPC access of tests 1-7. */
        check(m0.max_waits <= 1 && m1.max_waits <= 1, "ipc: no IPC access ever waited more than one cycle");
        check(m0.starved + m1.starved + q0.starved + q1.starved + g0.starved + g1.starved == 0, "no access was abandoned (starved)");
        $display("  longest IPC wait: core0 %0d, core1 %0d cycles; stalling slave: %0d, %0d",
                 m0.max_waits, m1.max_waits, q0.max_waits, q1.max_waits);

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
 * Bus-functional master: a picorv32-style valid/ready port. xfer raises
 * valid with the address/data at a falling edge, holds it until ready is
 * seen, samples rdata/err just before the rising edge that completes the
 * handshake (the slave's state, and so its combinational rdata, changes on
 * that edge), and drops valid right after it. A following xfer raises
 * valid again at the next falling edge, so two calls in a row are back to
 * back. `waits` counts the cycles valid was high before ready; an access
 * that waits GIVE_UP cycles is abandoned and counted in `starved`, so a
 * starving arbiter fails the test instead of hanging it.
 * ---------------------------------------------------------------------
 */
module bfm (
    input             clk,
    output reg        valid,
    output reg [11:0] addr,
    output reg [31:0] wdata,
    output reg [ 3:0] wstrb,
    input             ready,
    input      [31:0] rdata,
    input             err
);
    localparam integer GIVE_UP = 5000;   /* cycles: a master waiting longer is starved */

    reg [31:0] last_rdata;
    reg        last_err;
    integer    waits;
    integer    max_waits;   /* longest wait of any access so far */
    integer    starved;     /* accesses abandoned after GIVE_UP cycles */

    initial begin
        valid = 1'b0; addr = 12'h0; wdata = 32'h0; wstrb = 4'h0;
        last_rdata = 32'h0; last_err = 1'b0; waits = 0; max_waits = 0; starved = 0;
    end

    task xfer;
        input [11:0] a;
        input [31:0] d;
        input [ 3:0] s;
        begin
            @(negedge clk);
            valid = 1'b1; addr = a; wdata = d; wstrb = s;
            waits = 0;
            #1;
            while (!ready && waits < GIVE_UP) begin
                @(negedge clk);
                waits = waits + 1;
                #1;
            end
            if (waits > max_waits) max_waits = waits;
            if (!ready) starved = starved + 1;
            last_rdata = ready ? rdata : 32'hxxxx_xxxx;
            last_err   = ready ? err : 1'b0;
            @(posedge clk);
            #1;
            valid = 1'b0; wstrb = 4'h0;
        end
    endtask

    task write;
        input [11:0] a;
        input [31:0] d;
        xfer(a, d, 4'hF);
    endtask

    task read;
        input [11:0] a;
        xfer(a, 32'h0, 4'h0);
    endtask
endmodule

/* ---------------------------------------------------------------------
 * Stalling slave for the arbiter test: an access to address a waits
 * a[3:0] cycles before ready (0 = ready in its first cycle) and reads back
 * {master, a}, so a word delivered to the wrong master, or for the wrong
 * address, is visible. It counts `switches`: the master or address of the
 * access it is serving changing before that access's ready -- which is
 * what a grant moving in the middle of a transaction looks like from here.
 * ---------------------------------------------------------------------
 */
module slow_slave (
    input             clk,
    input             resetn,
    input             valid,
    input             master,
    input      [11:0] addr,
    output            ready,
    output     [31:0] rdata
);
    reg        busy;
    reg        cur_master;
    reg [11:0] cur_addr;
    reg [ 3:0] cnt;
    integer    switches;

    /* cycles already waited by this access: cnt while busy with the same
     * access, 0 on its first cycle */
    wire same = busy && cur_master == master && cur_addr == addr;
    wire [3:0] waited = same ? cnt : 4'd0;

    assign ready = valid && (waited == addr[3:0]);
    assign rdata = {19'b0, master, addr};

    always @(posedge clk) begin
        if (!resetn) begin
            busy     <= 1'b0;
            cnt      <= 4'd0;
            switches = 0;
        end else begin
            if (busy && valid && !same) switches = switches + 1;
            if (valid && !ready) begin
                busy       <= 1'b1;
                cur_master <= master;
                cur_addr   <= addr;
                cnt        <= waited + 4'd1;
            end else begin
                busy <= 1'b0;
                cnt  <= 4'd0;
            end
        end
    end
endmodule
