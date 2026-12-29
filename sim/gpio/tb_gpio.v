/* Standalone functional test for rtl/gpio/gpio.v.
 *
 * Two DUT instances, matching how soc.v uses the block:
 *   dutA  WIDTH=8, every pin may drive, DIR_RESET=0x0F, no debounce -- the
 *         bidirectional bank (the block's general case); its pad is modelled here the way
 *         board/basys3/top.v builds it: pad = oe ? o : external.
 *   dutB  WIDTH=6, OE_MASK=0x03, DIR_RESET=0x3F (so the mask must cut it to
 *         0x03), DEBOUNCE_CYCLES=4 -- a block with input-only pins and a
 *         debounce, like SWITCH/BUTTON; a width that is not a multiple of 8
 *         proves the clipping and byte_mask logic is not hardcoded.
 *
 * Same style as sim/seg7/tb_seg7.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump.
 *
 * Checks:
 *   1. Reset values: OUT/IN/IRQ_* = 0, DIR = DIR_RESET & OE_MASK, irq = 0.
 *   2. OUT, OUT_SET, OUT_CLR, OUT_XOR: change only the bits written, in the
 *      byte lanes wstrb enables, clip to WIDTH, read back as OUT; sel=0 is a
 *      no-op.
 *   3. DIR, DIR_SET, DIR_CLR likewise, and OE_MASK: a pin that cannot drive
 *      never gets a DIR bit, whatever is written (dutB), pins_oe = DIR.
 *   4. The bidirectional pad: a pin driven by the block reads back through IN
 *      (synchroniser latency, three clocks), an input pin follows the outside,
 *      and flipping DIR hands the pad from one side to the other.
 *   5. Edges (dutA): IRQ_RISE / IRQ_FALL pick the direction per pin, PEND is
 *      sticky and W1C per bit, irq falls only when every bit is clear.
 *   6. An edge in the same cycle as a W1C of its bit leaves the bit set; an
 *      IRQ_RISE write in the same cycle as the edge it enables catches it.
 *   7. Debounce (dutB): a pulse shorter than the sample period is filtered
 *      (no IN change, no PEND), a long one gives exactly one edge.
 *   8. The rest of the window (offset 0x2C..0x3C) reads 0 and ignores writes;
 *      bits above WIDTH read 0 and ignore writes.
 */

`timescale 1ns / 1ps

module tb_gpio;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 500_000;
    localparam integer DEBOUNCE   = 4;

    /* Register byte offsets (the block takes mem_addr[5:0]). */
    localparam [5:0] OUT   = 6'h00, SET   = 6'h04, CLR   = 6'h08, XOR  = 6'h0C,
                     IN    = 6'h10, DIR   = 6'h14, DSET  = 6'h18, DCLR = 6'h1C,
                     RISE  = 6'h20, FALL  = 6'h24, PEND  = 6'h28, UNUSED = 6'h2C;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- dutA: the bidirectional bank ---------------- */
    reg         selA   = 1'b0;
    reg  [5:0]  addrA  = 6'b0;
    reg  [3:0]  wstrbA = 4'b0;
    reg  [31:0] wdataA = 32'b0;
    wire [31:0] rdataA;
    wire [7:0]  oA, oeA;
    reg  [7:0]  extA = 8'b0;                       /* what the outside drives */
    wire [7:0]  padA = (oeA & oA) | (~oeA & extA); /* top.v: pad = oe ? o : external */
    wire        irqA;

    gpio #(.WIDTH(8), .OE_MASK(32'hFF), .DIR_RESET(32'h0F), .DEBOUNCE_CYCLES(0)) dutA (
        .clk(clk), .resetn(resetn), .sel(selA), .addr(addrA), .wstrb(wstrbA),
        .wdata(wdataA), .rdata(rdataA), .pins_o(oA), .pins_oe(oeA), .pins_i(padA), .irq(irqA));

    /* ---------------- dutB: input-only pins and a debounce ---------------- */
    reg         selB   = 1'b0;
    reg  [5:0]  addrB  = 6'b0;
    reg  [3:0]  wstrbB = 4'b0;
    reg  [31:0] wdataB = 32'b0;
    wire [31:0] rdataB;
    wire [5:0]  oB, oeB;
    reg  [5:0]  padB = 6'b0;
    wire        irqB;

    gpio #(.WIDTH(6), .OE_MASK(32'h03), .DIR_RESET(32'h3F), .DEBOUNCE_CYCLES(DEBOUNCE)) dutB (
        .clk(clk), .resetn(resetn), .sel(selB), .addr(addrB), .wstrb(wstrbB),
        .wdata(wdataB), .rdata(rdataB), .pins_o(oB), .pins_oe(oeB), .pins_i(padB), .irq(irqB));

    /* ---------------- bookkeeping ---------------- */
    integer errors = 0;
    integer checks = 0;

    task check;
        input [1023:0] label;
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

    /* ---------------- bus drivers (one per DUT) ---------------- */
    task wA;
        input [5:0] a; input [31:0] d; input [3:0] be;
        begin
            @(negedge clk);
            addrA = a; wdataA = d; wstrbA = be; selA = 1'b1;
            @(posedge clk);
            @(negedge clk);
            selA = 1'b0; wstrbA = 4'b0;
        end
    endtask

    /* Same, but starting from the negedge we are already at (no extra wait),
     * so the write is sampled by the very next posedge. */
    task wA_now;
        input [5:0] a; input [31:0] d; input [3:0] be;
        begin
            addrA = a; wdataA = d; wstrbA = be; selA = 1'b1;
            @(posedge clk);
            @(negedge clk);
            selA = 1'b0; wstrbA = 4'b0;
        end
    endtask

    task rA;
        input [5:0] a; output [31:0] d;
        begin
            @(negedge clk);
            addrA = a; wstrbA = 4'b0; selA = 1'b1;
            #1;
            d = rdataA;
            @(posedge clk);
            @(negedge clk);
            selA = 1'b0;
        end
    endtask

    task wB;
        input [5:0] a; input [31:0] d; input [3:0] be;
        begin
            @(negedge clk);
            addrB = a; wdataB = d; wstrbB = be; selB = 1'b1;
            @(posedge clk);
            @(negedge clk);
            selB = 1'b0; wstrbB = 4'b0;
        end
    endtask

    task rB;
        input [5:0] a; output [31:0] d;
        begin
            @(negedge clk);
            addrB = a; wstrbB = 4'b0; selB = 1'b1;
            #1;
            d = rdataB;
            @(posedge clk);
            @(negedge clk);
            selB = 1'b0;
        end
    endtask

    task do_reset;
        begin
            resetn = 1'b0;
            selA = 1'b0; wstrbA = 4'b0; selB = 1'b0; wstrbB = 4'b0;
            extA = 8'b0; padB = 6'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    reg [31:0] rd;
    integer i;

    /* ---------------- stimulus ---------------- */
    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_gpio.vcd");
            $dumpvars(0, tb_gpio);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        rA(OUT, rd);   check("1 A: OUT reset",       rd, 32'h00);
        rA(DIR, rd);   check("1 A: DIR = DIR_RESET", rd, 32'h0F);
        rA(IN,  rd);   check("1 A: IN reset",        rd, 32'h00);
        rA(RISE, rd);  check("1 A: IRQ_RISE reset",  rd, 32'h00);
        rA(FALL, rd);  check("1 A: IRQ_FALL reset",  rd, 32'h00);
        rA(PEND, rd);  check("1 A: PEND reset",      rd, 32'h00);
        check("1 A: irq low", irqA, 1'b0);
        check("1 A: pins_oe = DIR", oeA, 8'h0F);
        rB(DIR, rd);   check("1 B: DIR = DIR_RESET & OE_MASK", rd, 32'h03);
        rB(OUT, rd);   check("1 B: OUT reset",       rd, 32'h00);
        check("1 B: pins_oe = DIR", oeB, 6'h03);
        check("1 B: irq low", irqB, 1'b0);
        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 2. the OUT group ---- */
        wA(OUT, 32'hFFFF_FFFF, 4'hF);
        rA(OUT, rd);   check("2 A: write clips to WIDTH", rd, 32'hFF);
        wA(OUT, 32'h0000_0000, 4'b0000);
        rA(OUT, rd);   check("2 A: wstrb=0 leaves OUT", rd, 32'hFF);
        wA(OUT, 32'h0000_00A5, 4'b0001);
        rA(OUT, rd);   check("2 A: OUT replaces the value", rd, 32'hA5);
        wA(SET, 32'h0000_000A, 4'hF);
        rA(OUT, rd);   check("2 A: SET ors", rd, 32'hAF);
        wA(CLR, 32'h0000_0003, 4'hF);
        rA(OUT, rd);   check("2 A: CLR clears", rd, 32'hAC);
        wA(XOR, 32'h0000_00F0, 4'hF);
        rA(OUT, rd);   check("2 A: XOR flips", rd, 32'h5C);
        rA(SET, rd);   check("2 A: SET reads OUT", rd, 32'h5C);
        rA(CLR, rd);   check("2 A: CLR reads OUT", rd, 32'h5C);
        rA(XOR, rd);   check("2 A: XOR reads OUT", rd, 32'h5C);
        wA(SET, 32'hFFFF_FF00, 4'b1110);
        rA(OUT, rd);   check("2 A: SET only in the enabled lanes", rd, 32'h5C);
        @(negedge clk);
        addrA = OUT; wdataA = 32'h0; wstrbA = 4'hF; selA = 1'b0;   /* sel low during a write */
        @(posedge clk); @(negedge clk);
        wstrbA = 4'b0;
        rA(OUT, rd);   check("2 A: sel=0 is a no-op", rd, 32'h5C);
        check("2 A: pins_o = OUT", oA, 8'h5C);
        wB(OUT, 32'hFFFF_FFFF, 4'hF);
        rB(OUT, rd);   check("2 B: clips to 6 bits", rd, 32'h3F);
        wB(CLR, 32'hFFFF_FFFF, 4'hF);
        rB(OUT, rd);   check("2 B: CLR all", rd, 32'h00);
        $display("[%8t ns] test2 (OUT group) done", $time);

        /* ---- 3. DIR and OE_MASK ---- */
        wA(DIR, 32'h0000_00F0, 4'hF);
        rA(DIR, rd);   check("3 A: DIR write", rd, 32'hF0);
        wA(DSET, 32'h0000_0003, 4'hF);
        rA(DIR, rd);   check("3 A: DIR_SET", rd, 32'hF3);
        wA(DCLR, 32'h0000_0030, 4'hF);
        rA(DIR, rd);   check("3 A: DIR_CLR", rd, 32'hC3);
        rA(DSET, rd);  check("3 A: DIR_SET reads DIR", rd, 32'hC3);
        check("3 A: pins_oe follows DIR", oeA, 8'hC3);
        wB(DIR, 32'hFFFF_FFFF, 4'hF);
        rB(DIR, rd);   check("3 B: DIR cannot exceed OE_MASK", rd, 32'h03);
        wB(DCLR, 32'hFFFF_FFFF, 4'hF);
        wB(DSET, 32'hFFFF_FFFF, 4'hF);
        rB(DIR, rd);   check("3 B: DIR_SET cannot exceed OE_MASK", rd, 32'h03);
        wB(DIR, 32'h0000_0001, 4'hF);
        rB(DIR, rd);   check("3 B: DIR within the mask", rd, 32'h01);
        check("3 B: pins_oe follows DIR", oeB, 6'h01);
        $display("[%8t ns] test3 (DIR, OE_MASK) done", $time);

        /* ---- 4. the bidirectional pad ---- */
        do_reset;
        wA(DIR, 32'h0000_0010, 4'hF);                 /* pin 4 an output */
        wA(OUT, 32'h0000_0010, 4'hF);                 /* driving 1 */
        repeat (4) @(posedge clk);
        rA(IN, rd);    check("4 A: a driven pin reads back through IN", rd, 32'h10);
        wA(CLR, 32'h0000_0010, 4'hF);
        repeat (4) @(posedge clk);
        rA(IN, rd);    check("4 A: ... and follows OUT", rd, 32'h00);
        extA = 8'h01;                                 /* pin 0 is an input, the outside drives it */
        repeat (4) @(posedge clk);
        rA(IN, rd);    check("4 A: an input pin follows the outside", rd, 32'h01);
        wA(DIR, 32'h0000_0001, 4'hF);                 /* pin 0 becomes an output, OUT[0] = 0 */
        repeat (4) @(posedge clk);
        rA(IN, rd);    check("4 A: after DIR the pad is the block's (0), not the outside's (1)", rd, 32'h00);
        extA = 8'h00;
        $display("[%8t ns] test4 (bidirectional pad) done", $time);

        /* ---- 5. edges and PEND ---- */
        do_reset;
        wA(DIR, 32'h0000_0000, 4'hF);                 /* every pin an input */
        wA(RISE, 32'h0000_0002, 4'hF);                /* pin 1: rising only */
        wA(FALL, 32'h0000_0004, 4'hF);                /* pin 2: falling only */
        rA(RISE, rd);  check("5 A: IRQ_RISE read-back", rd, 32'h02);
        rA(FALL, rd);  check("5 A: IRQ_FALL read-back", rd, 32'h04);
        extA = 8'h06;                                 /* pins 1 and 2 go high */
        repeat (6) @(posedge clk);
        rA(PEND, rd);  check("5 A: rise on pin 1 only (pin 2 is falling-only)", rd, 32'h02);
        check("5 A: irq high", irqA, 1'b1);
        extA = 8'h00;                                 /* both fall */
        repeat (6) @(posedge clk);
        rA(PEND, rd);  check("5 A: fall on pin 2 added, fall on pin 1 ignored", rd, 32'h06);
        wA(PEND, 32'h0000_0002, 4'hF);
        rA(PEND, rd);  check("5 A: W1C clears only the written bit", rd, 32'h04);
        check("5 A: irq stays high while a bit is set", irqA, 1'b1);
        wA(PEND, 32'h0000_0004, 4'hF);
        rA(PEND, rd);  check("5 A: all clear", rd, 32'h00);
        check("5 A: irq low", irqA, 1'b0);
        wA(PEND, 32'hFFFF_FFFF, 4'hF);
        rA(PEND, rd);  check("5 A: W1C of clear bits stays clear", rd, 32'h00);
        $display("[%8t ns] test5 (edges) done", $time);

        /* ---- 6. coincident write and edge ---- */
        wA(RISE, 32'h0000_0008, 4'hF);                /* pin 3 rising */
        extA = 8'h08;
        repeat (6) @(posedge clk);
        rA(PEND, rd);  check("6 A: pin 3 pending from a first edge", rd, 32'h08);
        extA = 8'h00;                                 /* falling is not enabled: no new bit */
        repeat (6) @(posedge clk);
        extA = 8'h08;                                 /* the second rising edge */
        begin : wait_edge
            for (i = 0; i < 20; i = i + 1) begin
                @(negedge clk);
                if (dutA.rise[3]) disable wait_edge;
            end
        end
        wA_now(PEND, 32'h0000_0008, 4'hF);            /* W1C in the very cycle the edge lands */
        rA(PEND, rd);  check("6 A: an edge in the same cycle as a W1C leaves the bit set", rd, 32'h08);
        wA(PEND, 32'h0000_0008, 4'hF);
        rA(PEND, rd);  check("6 A: and a later W1C clears it", rd, 32'h00);
        extA = 8'h00;
        repeat (6) @(posedge clk);
        wA(RISE, 32'h0000_0000, 4'hF);                /* nothing enabled now */
        extA = 8'h10;                                 /* pin 4 rises, not enabled yet */
        begin : wait_edge2
            for (i = 0; i < 20; i = i + 1) begin
                @(negedge clk);
                if (dutA.rise[4]) disable wait_edge2;
            end
        end
        wA_now(RISE, 32'h0000_0010, 4'hF);            /* enable it in the very cycle of its edge */
        rA(PEND, rd);  check("6 A: enabling an edge in its own cycle catches it", rd, 32'h10);
        $display("[%8t ns] test6 (coincidence) done", $time);

        /* ---- 7. debounce (dutB) ---- */
        do_reset;
        wB(RISE, 32'h0000_0004, 4'hF);                /* pin 2: rising */
        wB(FALL, 32'h0000_0004, 4'hF);                /* pin 2: falling */
        /* a pulse of one clock, placed so it never overlaps a sampling cycle */
        @(posedge clk);
        while (!dutB.strobe) @(posedge clk);
        @(negedge clk); padB = 6'h04;
        @(negedge clk); padB = 6'h00;
        repeat (3 * DEBOUNCE) @(posedge clk);
        rB(IN, rd);    check("7 B: a pulse shorter than the sample period is filtered", rd, 32'h00);
        rB(PEND, rd);  check("7 B: ... and leaves no PEND bit", rd, 32'h00);
        padB = 6'h04;                                 /* a real edge */
        repeat (4 * DEBOUNCE) @(posedge clk);
        rB(IN, rd);    check("7 B: a long pulse reaches IN", rd, 32'h04);
        rB(PEND, rd);  check("7 B: ... and gives one PEND bit", rd, 32'h04);
        wB(PEND, 32'h0000_0004, 4'hF);
        padB = 6'h00;
        repeat (4 * DEBOUNCE) @(posedge clk);
        rB(IN, rd);    check("7 B: and its falling edge", rd, 32'h00);
        rB(PEND, rd);  check("7 B: ... also recorded", rd, 32'h04);
        $display("[%8t ns] test7 (debounce) done", $time);

        /* ---- 8. the rest of the window and the unused bits ---- */
        wA(UNUSED, 32'hFFFF_FFFF, 4'hF);
        rA(UNUSED, rd); check("8 A: offset 0x2C reads 0", rd, 32'h00);
        wA(6'h3C, 32'hFFFF_FFFF, 4'hF);
        rA(6'h3C, rd);  check("8 A: offset 0x3C reads 0", rd, 32'h00);
        rA(OUT, rd);    check("8 A: stray writes touched nothing", rd, 32'h00);
        wB(RISE, 32'hFFFF_FFFF, 4'hF);
        rB(RISE, rd);   check("8 B: IRQ_RISE keeps 6 bits", rd, 32'h3F);
        rB(IN, rd);     check("8 B: IN is read-only", rd, 32'h00);
        wB(IN, 32'hFFFF_FFFF, 4'hF);
        rB(IN, rd);     check("8 B: a write to IN changes nothing", rd, 32'h00);
        $display("[%8t ns] test8 (window, unused bits) done", $time);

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
