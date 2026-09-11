/* Standalone functional test for rtl/gpio_in.v.
 *
 * Two DUT instances, matching how soc.v uses the block: dut16 (WIDTH=16,
 * stands in for SWITCH) and dut4 (WIDTH=4, stands in for BUTTON). Both run
 * with SAMPLE_CYCLES=4 so the debounce/sample period is a handful of clocks
 * instead of 500000 -- fast to simulate, while still exercising the same
 * synchroniser -> strobe -> edge -> PEND pipeline as hardware.
 *
 * Same style as sim/tb_flash_cache.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump.
 *
 * Checks:
 *   1. Reset values: DATA/CFG/PEND = 0, irq = 0 (both instances).
 *   2. DATA follows a pin after sync + sample latency.
 *   3. A bounce burst shorter than one sample period -> exactly one edge
 *      recorded in PEND. Deterministic: stimulus is aligned to the DUT's
 *      internal `strobe` signal, referenced hierarchically.
 *   4. Each CFG mode (00/01/10/11) on rise and fall, on several pins at once.
 *   5. PEND W1C clears only written bits; irq drops only when all are clear.
 *   6. An edge in the same cycle as a W1C of that bit -> the bit stays set.
 *   7. CFG read-back, byte-wise wstrb, writes to DATA ignored, offset 0xC
 *      reads 0.
 *   8. The 4-pin instance reads 0 above bit 3 and above CFG bit 7, and
 *      ignores writes there.
 */

`timescale 1ns / 1ps

module tb_gpio_in;

    localparam integer CLK_PERIOD    = 10;
    localparam integer SAMPLE_CYCLES = 4;
    localparam integer TIMEOUT_NS    = 500_000;

    /* Register offsets (byte addresses within the 16-byte block). */
    localparam [3:0] OFF_DATA = 4'h0;
    localparam [3:0] OFF_CFG  = 4'h4;
    localparam [3:0] OFF_PEND = 4'h8;
    localparam [3:0] OFF_UNUSED = 4'hC;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT 16 (switches stand-in) ---------------- */

    reg  [15:0] pins16  = 16'b0;
    reg         sel16   = 1'b0;
    reg  [3:0]  addr16  = 4'b0;
    reg  [3:0]  wstrb16 = 4'b0;
    reg  [31:0] wdata16 = 32'b0;
    wire [31:0] rdata16;
    wire        irq16;

    gpio_in #(.WIDTH(16), .SAMPLE_CYCLES(SAMPLE_CYCLES)) dut16 (
        .clk    (clk),
        .resetn (resetn),
        .pins   (pins16),
        .sel    (sel16),
        .addr   (addr16),
        .wstrb  (wstrb16),
        .wdata  (wdata16),
        .rdata  (rdata16),
        .irq    (irq16)
    );

    /* ---------------- DUT 4 (buttons stand-in) ---------------- */

    reg  [3:0]  pins4  = 4'b0;
    reg         sel4   = 1'b0;
    reg  [3:0]  addr4  = 4'b0;
    reg  [3:0]  wstrb4 = 4'b0;
    reg  [31:0] wdata4 = 32'b0;
    wire [31:0] rdata4;
    wire        irq4;

    gpio_in #(.WIDTH(4), .SAMPLE_CYCLES(SAMPLE_CYCLES)) dut4 (
        .clk    (clk),
        .resetn (resetn),
        .pins   (pins4),
        .sel    (sel4),
        .addr   (addr4),
        .wstrb  (wstrb4),
        .wdata  (wdata4),
        .rdata  (rdata4),
        .irq    (irq4)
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
            sel16  = 1'b0; wstrb16 = 4'b0;
            sel4   = 1'b0; wstrb4  = 4'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- bus drivers, DUT16 ---------------- */

    task d16_write;
        input [3:0]  a;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            addr16 = a; wdata16 = d; wstrb16 = be; sel16 = 1'b1;
            @(posedge clk);
            @(negedge clk);
            sel16 = 1'b0; wstrb16 = 4'b0;
        end
    endtask

    task d16_read;
        input  [3:0]  a;
        output [31:0] d;
        begin
            @(negedge clk);
            addr16 = a; wstrb16 = 4'b0; sel16 = 1'b1;
            #1;
            d = rdata16;
            @(posedge clk);
            @(negedge clk);
            sel16 = 1'b0;
        end
    endtask

    /* ---------------- bus drivers, DUT4 ---------------- */

    task d4_write;
        input [3:0]  a;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            addr4 = a; wdata4 = d; wstrb4 = be; sel4 = 1'b1;
            @(posedge clk);
            @(negedge clk);
            sel4 = 1'b0; wstrb4 = 4'b0;
        end
    endtask

    task d4_read;
        input  [3:0]  a;
        output [31:0] d;
        begin
            @(negedge clk);
            addr4 = a; wstrb4 = 4'b0; sel4 = 1'b1;
            #1;
            d = rdata4;
            @(posedge clk);
            @(negedge clk);
            sel4 = 1'b0;
        end
    endtask

    /* Align to the exact cycle where dut16's internal sample strobe fires,
     * so bounce/collision stimulus lands at a known offset from the next
     * sample instant instead of racing it. Referenced hierarchically, as
     * the plan allows for this testbench. */
    task wait_for_strobe16;
        begin
            @(posedge clk);
            while (!dut16.strobe) @(posedge clk);
        end
    endtask

    reg [31:0] rd;

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_gpio_in.vcd");
            $dumpvars(0, tb_gpio_in);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        d16_read(OFF_DATA, rd); check_eq32("test1: dut16 DATA at reset", rd, 32'h0);
        d16_read(OFF_CFG,  rd); check_eq32("test1: dut16 CFG at reset",  rd, 32'h0);
        d16_read(OFF_PEND, rd); check_eq32("test1: dut16 PEND at reset", rd, 32'h0);
        check_eq1("test1: dut16 irq at reset", irq16, 1'b0);

        d4_read(OFF_DATA, rd); check_eq32("test1: dut4 DATA at reset", rd, 32'h0);
        d4_read(OFF_CFG,  rd); check_eq32("test1: dut4 CFG at reset",  rd, 32'h0);
        d4_read(OFF_PEND, rd); check_eq32("test1: dut4 PEND at reset", rd, 32'h0);
        check_eq1("test1: dut4 irq at reset", irq4, 1'b0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 7. CFG read-back, byte-wise wstrb, DATA writes ignored,
         *        offset 0xC reads 0 -- run on the clean post-reset state. */
        d16_write(OFF_CFG, 32'hAABBCCDD, 4'b0101);       /* bytes 0,2 only */
        d16_read(OFF_CFG, rd);
        check_eq32("test7: byte-wise CFG write (bytes 0,2)", rd, 32'h00BB00DD);

        d16_write(OFF_CFG, 32'h11223344, 4'b1010);       /* bytes 1,3 only */
        d16_read(OFF_CFG, rd);
        check_eq32("test7: byte-wise CFG write (bytes 1,3)", rd, 32'h11BB33DD);

        d16_read(OFF_DATA, rd);
        check_eq32("test7: DATA before ignored write", rd, 32'h0);
        d16_write(OFF_DATA, 32'hFFFFFFFF, 4'hF);
        d16_read(OFF_DATA, rd);
        check_eq32("test7: DATA write ignored (RO)", rd, 32'h0);

        d16_read(OFF_UNUSED, rd);
        check_eq32("test7: offset 0xC reads 0", rd, 32'h0);

        $display("[%8t ns] test7 (CFG/wstrb/RO/unused) done", $time);

        /* Clean CFG back to 0 for the rest of the test. */
        do_reset;
        $display("[%8t ns] reset released (2)", $time);

        /* ---- 2. DATA follows a pin after sync + sample latency ---- */
        pins16[0] = 1'b1;
        repeat (2 * SAMPLE_CYCLES + 4) @(posedge clk);
        d16_read(OFF_DATA, rd);
        check_eq32("test2: DATA follows pin high", rd, 32'h0001);

        pins16[0] = 1'b0;
        repeat (2 * SAMPLE_CYCLES + 4) @(posedge clk);
        d16_read(OFF_DATA, rd);
        check_eq32("test2: DATA follows pin low", rd, 32'h0000);

        $display("[%8t ns] test2 (DATA follows pin) done", $time);

        /* ---- 3. bounce burst -> exactly one edge ---- */
        /* pin 2, CFG = BOTH (bits 5:4 = 2'b11) */
        d16_write(OFF_CFG, 32'h0000_0030, 4'hF);

        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[2] = 1'b1;
        #1 pins16[2] = 1'b0;
        #1 pins16[2] = 1'b1;
        #1 pins16[2] = 1'b0;
        #1 pins16[2] = 1'b1;    /* settles high, well inside one clk period */

        wait_for_strobe16;
        @(posedge clk);         /* PEND update from this strobe has landed */

        d16_read(OFF_PEND, rd);
        check_eq32("test3: bounce burst -> exactly one PEND bit", rd, 32'h0004);
        check_eq1("test3: irq asserted after bounce-up", irq16, 1'b1);

        d16_write(OFF_PEND, 32'h0000_0004, 4'hF);       /* clear */
        d16_read(OFF_PEND, rd);
        check_eq32("test3: PEND cleared after bounce-up", rd, 32'h0000);
        check_eq1("test3: irq clear after bounce-up ack", irq16, 1'b0);

        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[2] = 1'b0;
        #1 pins16[2] = 1'b1;
        #1 pins16[2] = 1'b0;    /* settles low */

        wait_for_strobe16;
        @(posedge clk);

        d16_read(OFF_PEND, rd);
        check_eq32("test3: bounce burst (falling) -> exactly one PEND bit", rd, 32'h0004);
        d16_write(OFF_PEND, 32'h0000_0004, 4'hF);

        $display("[%8t ns] test3 (bounce filtering) done", $time);

        /* ---- 4. every CFG mode on rise and fall, several pins at once ---- */
        /* pin8=OFF pin9=RISING pin10=FALLING pin11=BOTH; all within CFG
         * byte 2 (bits 23:16). */
        d16_write(OFF_CFG, 32'h00E4_0000, 4'b0100);

        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[11:8] = 4'b1111;   /* rising edge on all four */

        wait_for_strobe16;
        @(posedge clk);

        d16_read(OFF_PEND, rd);
        check_eq32("test4: rising edges, mixed CFG modes", rd, 32'h0A00);
        d16_write(OFF_PEND, 32'h0000_0A00, 4'hF);

        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[11:8] = 4'b0000;   /* falling edge on all four */

        wait_for_strobe16;
        @(posedge clk);

        d16_read(OFF_PEND, rd);
        check_eq32("test4: falling edges, mixed CFG modes", rd, 32'h0C00);
        d16_write(OFF_PEND, 32'h0000_0C00, 4'hF);

        $display("[%8t ns] test4 (CFG modes) done", $time);

        /* ---- 5. W1C clears only written bits; irq drops only when
         *        every pending bit is clear ---- */
        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[11:8] = 4'b1111;   /* pin9 (rising), pin11 (both) pend */

        wait_for_strobe16;
        @(posedge clk);

        d16_read(OFF_PEND, rd);
        check_eq32("test5: two bits pending before selective clear", rd, 32'h0A00);
        check_eq1("test5: irq asserted with two bits pending", irq16, 1'b1);

        d16_write(OFF_PEND, 32'h0000_0200, 4'hF);        /* clear bit 9 only */
        d16_read(OFF_PEND, rd);
        check_eq32("test5: only bit 9 cleared", rd, 32'h0800);
        check_eq1("test5: irq still asserted (bit 11 pending)", irq16, 1'b1);

        d16_write(OFF_PEND, 32'h0000_0800, 4'hF);        /* clear bit 11 too */
        d16_read(OFF_PEND, rd);
        check_eq32("test5: all bits clear", rd, 32'h0000);
        check_eq1("test5: irq drops once all pending bits clear", irq16, 1'b0);

        $display("[%8t ns] test5 (selective W1C / irq) done", $time);

        /* ---- 6. edge in the same cycle as a W1C of that bit -> stays set ---- */
        /* Clean slate: reset both DUTs, then wire only pin 11 to BOTH so no
         * other pin can contribute a stray PEND bit in this section. */
        do_reset;
        pins16 = 16'b0;
        d16_write(OFF_CFG, 32'h00C0_0000, 4'hF);   /* pin11: bits 23:22 = 2'b11 */

        /* Get bit 11 pending via a clean rising edge, left uncleared. */
        wait_for_strobe16;
        @(posedge clk);
        #1 pins16[11] = 1'b1;

        wait_for_strobe16;
        @(posedge clk);
        d16_read(OFF_PEND, rd);
        check_eq32("test6: bit 11 pending before collision", rd, 32'h0800);

        /* Align to a strobe boundary (call it E0; the next strobe lands at
         * E0 + SAMPLE_CYCLES), start a falling transition on pin11 right
         * away so it is long since settled by the time that next strobe
         * evaluates the edge, then assert a W1C of bit 11 on the bus so it
         * is still asserted going into that exact strobe edge -- landing
         * the write-clear and the new hit on the very same PEND update. */
        wait_for_strobe16;
        @(negedge clk);
        pins16[11] = 1'b0;                 /* starts the falling transition */

        repeat (SAMPLE_CYCLES - 1) @(posedge clk);   /* advance to just before the next strobe edge */
        @(negedge clk);
        addr16  = OFF_PEND;
        wdata16 = 32'h0000_0800;
        wstrb16 = 4'hF;
        sel16   = 1'b1;                    /* W1C of bit 11 asserted ... */

        @(posedge clk);                    /* ... on the same edge the falling-edge hit lands */
        @(negedge clk);
        sel16 = 1'b0; wstrb16 = 4'b0;

        d16_read(OFF_PEND, rd);
        check_eq32("test6: set wins over simultaneous clear", rd, 32'h0800);

        d16_write(OFF_PEND, 32'h0000_0800, 4'hF);        /* clean up */
        d16_read(OFF_PEND, rd);
        check_eq32("test6: plain clear works afterwards", rd, 32'h0000);

        $display("[%8t ns] test6 (set wins over clear) done", $time);

        /* ---- 8. dut4: bits/CFG bits above WIDTH read 0, writes ignored ---- */
        d4_write(OFF_CFG, 32'hFFFF_FFFF, 4'hF);
        d4_read(OFF_CFG, rd);
        check_eq32("test8: dut4 CFG write clipped to CFGW=8 bits", rd, 32'h0000_00FF);

        d4_write(OFF_PEND, 32'hFFFF_FFFF, 4'hF);         /* W1C of all-zero PEND: no-op */
        d4_read(OFF_PEND, rd);
        check_eq32("test8: dut4 PEND stays 0 (nothing was pending)", rd, 32'h0000_0000);

        d4_read(OFF_DATA, rd);
        check_eq32("test8: dut4 DATA before ignored write", rd, 32'h0);
        d4_write(OFF_DATA, 32'hFFFF_FFFF, 4'hF);
        d4_read(OFF_DATA, rd);
        check_eq32("test8: dut4 DATA write ignored (RO)", rd, 32'h0);

        d4_read(OFF_UNUSED, rd);
        check_eq32("test8: dut4 offset 0xC reads 0", rd, 32'h0);

        $display("[%8t ns] test8 (dut4 width clipping) done", $time);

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
