/* Standalone functional test for rtl/soc/busfault.v -- no soc.v, no firmware
 * build. Same style as sim/gpio/tb_gpio.v: an `errors` counter, a summary
 * with RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd
 * dump.
 *
 * `fault` is driven here as a single-clock pulse for every legitimate test
 * case, mirroring the contract rtl/soc/tile.v's `fault_strobe = unmapped_sel &&
 * mem_ready` provides in the real SoC (see the long comment there for why
 * that is exactly one cycle, never two, for a single transaction).
 *
 * Checks:
 *   1. CRITICAL: a single one-cycle fault sets PEND[0] and leaves PEND[1]
 *      (overflow) CLEAR. This is the test that proves the module does not
 *      spuriously double-count a properly-qualified single access -- the
 *      whole point of the once-per-transaction strobe requirement.
 *   1b. Documents the failure mode the above guards against: a fault held
 *       for TWO cycles (i.e. tile.v's contract violated) is correctly seen
 *       by this module as two separate faults and DOES set overflow. Not a
 *       defect -- proof that busfault.v's correctness depends on the
 *       contract, which is exactly why tile.v goes to the trouble of
 *       deriving the strobe from mem_ready instead of the raw decode.
 *   2. ADDR/INFO hold the faulting address and the correct write/fetch
 *      flags, for a read fault, a write fault, and an instruction-fetch
 *      fault.
 *   3. A second fault while PEND[0] is set sets overflow and does NOT
 *      change ADDR/INFO (first fault wins).
 *   4. W1C: writing 1 to PEND[0] clears it; writing 0 leaves it; after
 *      clearing, a new fault latches a NEW address. Bit 1 (overflow)
 *      clears independently of bit 0.
 *   5. irq tracks |PEND and drops when PEND is cleared.
 *   6. Set-wins-over-clear: a fault landing the same cycle as a W1C of
 *      PEND[0] is not lost -- PEND[0] ends up set, and (per busfault.v's
 *      documented "case A" rule) is treated as a fresh first fault, so
 *      ADDR/INFO latch the NEW access.
 *   7. Reads are combinational and have no side effects (reading PEND
 *      twice gives the same value).
 */

`timescale 1ns / 1ps

module tb_busfault;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 200_000;

    /* Register offsets (byte addresses within the 16-byte block). */
    localparam [3:0] OFF_ADDR   = 4'h0;
    localparam [3:0] OFF_INFO   = 4'h4;
    localparam [3:0] OFF_PEND   = 4'h8;
    localparam [3:0] OFF_UNUSED = 4'hC;

    localparam [31:0] INFO_WRITE = 32'h0000_0001;
    localparam [31:0] INFO_INSTR = 32'h0000_0002;
    localparam [31:0] PEND_FAULT = 32'h0000_0001;
    localparam [31:0] PEND_OVFL  = 32'h0000_0002;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    reg         fault          = 1'b0;
    reg  [31:0] fault_addr     = 32'b0;
    reg         fault_is_write = 1'b0;
    reg         fault_is_instr = 1'b0;

    reg  [3:0]  addr  = 4'b0;
    reg         sel   = 1'b0;
    reg  [3:0]  wstrb = 4'b0;
    reg  [31:0] wdata = 32'b0;
    wire [31:0] rdata;
    wire        irq;

    busfault dut (
        .clk            (clk),
        .resetn         (resetn),

        .fault          (fault),
        .fault_addr     (fault_addr),
        .fault_is_write (fault_is_write),
        .fault_is_instr (fault_is_instr),

        .sel    (sel),
        .addr   (addr),
        .wstrb  (wstrb),
        .wdata  (wdata),
        .rdata  (rdata),
        .irq    (irq)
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

    task check_eq1;
        input [255:0] label;
        input         got;
        input         want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got %0b (expected %0b)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- reset ---------------- */

    task do_reset;
        begin
            resetn = 1'b0;
            sel = 1'b0; wstrb = 4'b0;
            fault = 1'b0; fault_addr = 32'b0;
            fault_is_write = 1'b0; fault_is_instr = 1'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- bus drivers ---------------- */

    task bus_write;
        input [3:0]  a;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            addr = a; wdata = d; wstrb = be; sel = 1'b1;
            @(posedge clk);
            @(negedge clk);
            sel = 1'b0; wstrb = 4'b0;
        end
    endtask

    task bus_read;
        input  [3:0]  a;
        output [31:0] d;
        begin
            @(negedge clk);
            addr = a; wstrb = 4'b0; sel = 1'b1;
            #1;
            d = rdata;
            @(posedge clk);
            @(negedge clk);
            sel = 1'b0;
        end
    endtask

    /* A single-clock fault strobe -- the contract rtl/soc/tile.v guarantees for
     * a real transaction (see the file header comment). */
    task pulse_fault;
        input [31:0] a;
        input        is_w;
        input        is_i;
        begin
            @(negedge clk);
            fault_addr = a; fault_is_write = is_w; fault_is_instr = is_i;
            fault = 1'b1;
            @(posedge clk);
            @(negedge clk);
            fault = 1'b0;
        end
    endtask

    /* A fault strobe held for TWO clocks -- deliberately violates the
     * contract, used only in test 1b to show what busfault.v does if it
     * ever is (over)fed such a strobe: NOT a defect in this module. */
    task pulse_fault_2cyc;
        input [31:0] a;
        input        is_w;
        input        is_i;
        begin
            @(negedge clk);
            fault_addr = a; fault_is_write = is_w; fault_is_instr = is_i;
            fault = 1'b1;
            @(posedge clk);
            @(posedge clk);
            @(negedge clk);
            fault = 1'b0;
        end
    endtask

    /* A fault strobe landing on the exact same clock as a W1C write to
     * PEND -- the set-wins-over-clear collision (test 6). */
    task pulse_fault_and_clear;
        input [31:0] a;
        input        is_w;
        input        is_i;
        input [31:0] pend_wdata;
        begin
            @(negedge clk);
            fault_addr = a; fault_is_write = is_w; fault_is_instr = is_i;
            fault = 1'b1;
            addr = OFF_PEND; wdata = pend_wdata; wstrb = 4'hF; sel = 1'b1;
            @(posedge clk);
            @(negedge clk);
            fault = 1'b0; sel = 1'b0; wstrb = 4'b0;
        end
    endtask

    reg [31:0] rd, rd2;

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_busfault.vcd");
            $dumpvars(0, tb_busfault);
        end

        /* ---- reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        bus_read(OFF_ADDR, rd); check_eq32("reset: ADDR", rd, 32'h0);
        bus_read(OFF_INFO, rd); check_eq32("reset: INFO", rd, 32'h0);
        bus_read(OFF_PEND, rd); check_eq32("reset: PEND", rd, 32'h0);
        check_eq1("reset: irq", irq, 1'b0);

        bus_read(OFF_UNUSED, rd); check_eq32("reset: offset 0xC reads 0", rd, 32'h0);

        $display("[%8t ns] test (reset values) done", $time);

        /* ---- 1. CRITICAL: a single fault sets PEND[0], leaves PEND[1] (overflow) CLEAR ---- */
        pulse_fault(32'h0000_1234, 1'b0, 1'b0);

        bus_read(OFF_PEND, rd);
        check_eq32("*** CRITICAL *** single fault: PEND[0] set", rd & PEND_FAULT, PEND_FAULT);
        check_eq32("*** CRITICAL *** single fault: PEND[1] (overflow) MUST stay clear", rd & PEND_OVFL, 32'h0);
        check_eq1("single fault: irq asserted", irq, 1'b1);

        bus_read(OFF_ADDR, rd); check_eq32("single fault: ADDR", rd, 32'h0000_1234);
        bus_read(OFF_INFO, rd); check_eq32("single fault: INFO (read)", rd, 32'h0);

        bus_write(OFF_PEND, PEND_FAULT, 4'hF);   /* clear for the next test */
        bus_read(OFF_PEND, rd); check_eq32("single fault: PEND cleared", rd, 32'h0);
        check_eq1("single fault: irq clear after ack", irq, 1'b0);

        $display("[%8t ns] test1 (single fault -> no overflow) done", $time);

        /* ---- 1b. contract violation, for contrast: a 2-cycle strobe IS
         *          seen as two faults and DOES raise overflow. Confirms
         *          the mechanism, does not contradict test 1. ---- */
        pulse_fault_2cyc(32'h0000_5678, 1'b0, 1'b0);

        bus_read(OFF_PEND, rd);
        check_eq32("1b: 2-cycle strobe sets PEND[0]", rd & PEND_FAULT, PEND_FAULT);
        check_eq32("1b: 2-cycle strobe also sets overflow (contract violation)", rd & PEND_OVFL, PEND_OVFL);

        bus_write(OFF_PEND, PEND_FAULT | PEND_OVFL, 4'hF);
        bus_read(OFF_PEND, rd); check_eq32("1b: cleanup", rd, 32'h0);

        $display("[%8t ns] test1b (2-cycle strobe -> overflow, contrast case) done", $time);

        /* ---- 2. ADDR/INFO for read, write and instruction-fetch faults ---- */
        pulse_fault(32'h0001_0000, 1'b0, 1'b0);          /* read */
        bus_read(OFF_ADDR, rd); check_eq32("test2: read-fault ADDR", rd, 32'h0001_0000);
        bus_read(OFF_INFO, rd); check_eq32("test2: read-fault INFO", rd, 32'h0);
        bus_write(OFF_PEND, PEND_FAULT, 4'hF);

        pulse_fault(32'h0002_0000, 1'b1, 1'b0);          /* write */
        bus_read(OFF_ADDR, rd); check_eq32("test2: write-fault ADDR", rd, 32'h0002_0000);
        bus_read(OFF_INFO, rd); check_eq32("test2: write-fault INFO", rd, INFO_WRITE);
        bus_write(OFF_PEND, PEND_FAULT, 4'hF);

        pulse_fault(32'h0000_0000, 1'b0, 1'b1);          /* instruction fetch */
        bus_read(OFF_ADDR, rd); check_eq32("test2: fetch-fault ADDR", rd, 32'h0000_0000);
        bus_read(OFF_INFO, rd); check_eq32("test2: fetch-fault INFO", rd, INFO_INSTR);
        bus_write(OFF_PEND, PEND_FAULT, 4'hF);

        $display("[%8t ns] test2 (ADDR/INFO per access kind) done", $time);

        /* ---- 3. first-fault-wins: a second fault while PEND[0] is set
         *        sets overflow and does not disturb ADDR/INFO ---- */
        pulse_fault(32'hAAAA_0000, 1'b0, 1'b0);
        bus_read(OFF_ADDR, rd); check_eq32("test3: first fault ADDR latched", rd, 32'hAAAA_0000);

        pulse_fault(32'hBBBB_0000, 1'b1, 1'b1);          /* arrives while still pending */
        bus_read(OFF_PEND, rd);
        check_eq32("test3: second fault sets overflow", rd, PEND_FAULT | PEND_OVFL);
        bus_read(OFF_ADDR, rd); check_eq32("test3: ADDR NOT overwritten by second fault", rd, 32'hAAAA_0000);
        bus_read(OFF_INFO, rd); check_eq32("test3: INFO NOT overwritten by second fault", rd, 32'h0);
        check_eq1("test3: irq still asserted", irq, 1'b1);

        $display("[%8t ns] test3 (first fault wins / overflow) done", $time);

        /* ---- 4. W1C semantics ---- */
        bus_write(OFF_PEND, 32'h0, 4'hF);                /* write 0: no-op */
        bus_read(OFF_PEND, rd);
        check_eq32("test4: writing 0 leaves PEND unchanged", rd, PEND_FAULT | PEND_OVFL);

        bus_write(OFF_PEND, PEND_FAULT, 4'hF);           /* clear bit 0 only */
        bus_read(OFF_PEND, rd);
        check_eq32("test4: clearing bit 0 leaves overflow set", rd, PEND_OVFL);
        check_eq1("test4: irq still asserted (overflow pending)", irq, 1'b1);

        bus_write(OFF_PEND, PEND_OVFL, 4'hF);            /* clear bit 1 too */
        bus_read(OFF_PEND, rd);
        check_eq32("test4: both bits clear", rd, 32'h0);
        check_eq1("test4: irq drops once PEND is fully clear", irq, 1'b0);

        pulse_fault(32'hCCCC_0000, 1'b0, 1'b0);          /* fresh fault after clearing */
        bus_read(OFF_ADDR, rd); check_eq32("test4: new fault after clear latches NEW address", rd, 32'hCCCC_0000);
        bus_read(OFF_PEND, rd); check_eq32("test4: new fault sets PEND[0], not overflow", rd, PEND_FAULT);

        bus_write(OFF_PEND, PEND_FAULT, 4'hF);
        $display("[%8t ns] test4 (W1C semantics) done", $time);

        /* ---- 5. irq tracks |PEND (also exercised throughout, explicit check here) ---- */
        check_eq1("test5: irq clear on empty PEND", irq, 1'b0);
        pulse_fault(32'h0000_0040, 1'b0, 1'b0);
        check_eq1("test5: irq asserted immediately after a fault", irq, 1'b1);
        bus_write(OFF_PEND, PEND_FAULT, 4'hF);
        check_eq1("test5: irq drops immediately after clear", irq, 1'b0);

        $display("[%8t ns] test5 (irq = |PEND) done", $time);

        /* ---- 6. set-wins-over-clear: a fault landing the same cycle as a
         *        W1C of PEND[0] is not lost. busfault.v treats this as a
         *        fresh first fault (the clear vacates bit 0 the same
         *        cycle), so ADDR/INFO latch the NEW access. ---- */
        pulse_fault(32'hDDDD_0000, 1'b0, 1'b0);          /* an existing, unserviced fault */
        bus_read(OFF_PEND, rd); check_eq32("test6: fault pending before collision", rd, PEND_FAULT);

        pulse_fault_and_clear(32'hEEEE_0000, 1'b1, 1'b0, PEND_FAULT);

        bus_read(OFF_PEND, rd);
        check_eq32("test6: PEND[0] NOT lost to the simultaneous clear", rd, PEND_FAULT);
        check_eq32("test6: PEND[1] (overflow) not spuriously set", rd & PEND_OVFL, 32'h0);
        bus_read(OFF_ADDR, rd); check_eq32("test6: ADDR is the colliding fault's address", rd, 32'hEEEE_0000);
        bus_read(OFF_INFO, rd); check_eq32("test6: INFO is the colliding fault's info", rd, INFO_WRITE);

        bus_write(OFF_PEND, PEND_FAULT, 4'hF);
        bus_read(OFF_PEND, rd); check_eq32("test6: cleanup", rd, 32'h0);

        $display("[%8t ns] test6 (set wins over simultaneous clear) done", $time);

        /* ---- 7. reads are combinational and side-effect-free ---- */
        pulse_fault(32'hF000_0000, 1'b1, 1'b1);
        bus_read(OFF_PEND, rd);
        bus_read(OFF_PEND, rd2);
        check_eq32("test7: PEND read once", rd, PEND_FAULT);
        check_eq32("test7: PEND read again, unchanged by the first read", rd2, PEND_FAULT);

        bus_read(OFF_ADDR, rd);
        bus_read(OFF_ADDR, rd2);
        check_eq32("test7: ADDR stable across repeated reads (1)", rd, 32'hF000_0000);
        check_eq32("test7: ADDR stable across repeated reads (2)", rd2, 32'hF000_0000);

        bus_write(OFF_PEND, PEND_FAULT, 4'hF);
        $display("[%8t ns] test7 (combinational, no read side effects) done", $time);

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
