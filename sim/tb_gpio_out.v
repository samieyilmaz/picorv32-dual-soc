/* Standalone functional test for rtl/gpio_out.v.
 *
 * Two DUT instances, matching how soc.v uses the block: dut2 (WIDTH=2,
 * stands in for JA_GPIO) and dut5 (WIDTH=5, an arbitrary non-2,
 * non-byte-aligned width to prove the clipping/byte_mask logic isn't
 * hardcoded to WIDTH=2).
 *
 * Same style as sim/tb_seg7.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump.
 *
 * Checks:
 *   1. Reset values: pins/rdata = 0 (both instances).
 *   2. A write updates pins and rdata combinationally after the write
 *      cycle -- no wait states, same contract soc.v's LED instance relies on.
 *   3. Bits above WIDTH-1 read 0 and ignore writes, regardless of what is
 *      written -- dut2 clips a full 0xFFFFFFFF write to 2'b11.
 *   4. Byte-wise wstrb: dut5's 5 bits all live in byte 0, so a write with
 *      wstrb byte 0 clear leaves pins unchanged even though wdata's low
 *      byte carries new bits.
 *   5. sel=0 during a write attempt is a no-op: pins/rdata stay put.
 *   6. OUT_SET / OUT_CLR / OUT_XOR (addr 1..3) change only the bits written
 *      (and only in the byte lanes wstrb enables), clip to WIDTH, read back
 *      as OUT, and OUT itself still replaces the whole value.
 */

`timescale 1ns / 1ps

module tb_gpio_out;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 200_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT 2 (JA_GPIO stand-in) ---------------- */

    reg         sel2   = 1'b0;
    reg  [1:0]  addr2  = 2'b0;
    reg  [3:0]  wstrb2 = 4'b0;
    reg  [31:0] wdata2 = 32'b0;
    wire [31:0] rdata2;
    wire [1:0]  pins2;

    gpio_out #(.WIDTH(2)) dut2 (
        .clk    (clk),
        .resetn (resetn),
        .sel    (sel2),
        .addr   (addr2),
        .wstrb  (wstrb2),
        .wdata  (wdata2),
        .rdata  (rdata2),
        .pins   (pins2)
    );

    /* ---------------- DUT 5 (odd, non-byte-aligned width) ---------------- */

    reg         sel5   = 1'b0;
    reg  [1:0]  addr5  = 2'b0;
    reg  [3:0]  wstrb5 = 4'b0;
    reg  [31:0] wdata5 = 32'b0;
    wire [31:0] rdata5;
    wire [4:0]  pins5;

    gpio_out #(.WIDTH(5)) dut5 (
        .clk    (clk),
        .resetn (resetn),
        .sel    (sel5),
        .addr   (addr5),
        .wstrb  (wstrb5),
        .wdata  (wdata5),
        .rdata  (rdata5),
        .pins   (pins5)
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

    task check_eq5;
        input [255:0] label;
        input [4:0]   got;
        input [4:0]   want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got %05b (expected %05b)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- reset ---------------- */

    task do_reset;
        begin
            resetn = 1'b0;
            sel2 = 1'b0; wstrb2 = 4'b0;
            sel5 = 1'b0; wstrb5 = 4'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- bus drivers ---------------- */

    task d2_write;
        input [31:0] d;
        input [3:0]  be;
        input        do_sel;
        begin
            @(negedge clk);
            wdata2 = d; wstrb2 = be; sel2 = do_sel;
            @(posedge clk);
            @(negedge clk);
            sel2 = 1'b0; wstrb2 = 4'b0;
        end
    endtask

    task d5_write;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            wdata5 = d; wstrb5 = be; sel5 = 1'b1;
            @(posedge clk);
            @(negedge clk);
            sel5 = 1'b0; wstrb5 = 4'b0;
        end
    endtask

    reg [31:0] rd;

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_gpio_out.vcd");
            $dumpvars(0, tb_gpio_out);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        check_eq32("test1: dut2 rdata at reset", rdata2, 32'h0);
        check_eq32("test1: dut2 pins at reset (as 32b)", {30'b0, pins2}, 32'h0);
        check_eq32("test1: dut5 rdata at reset", rdata5, 32'h0);
        check_eq5 ("test1: dut5 pins at reset", pins5, 5'b0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 2. a write updates pins/rdata ---- */
        d2_write(32'h0000_0002, 4'hF, 1'b1);   /* bit0=0, bit1=1 */
        check_eq32("test2: dut2 rdata after write", rdata2, 32'h0000_0002);
        check_eq32("test2: dut2 pins after write (as 32b)", {30'b0, pins2}, 32'h0000_0002);

        $display("[%8t ns] test2 (write updates pins/rdata) done", $time);

        /* ---- 3. bits above WIDTH-1 clip, regardless of what is written --
         *        dut2 (WIDTH=2) against a full 0xFFFFFFFF write. */
        d2_write(32'hFFFF_FFFF, 4'hF, 1'b1);
        check_eq32("test3: dut2 clips to 2'b11", rdata2, 32'h0000_0003);
        check_eq32("test3: dut2 pins clip to 2'b11 (as 32b)", {30'b0, pins2}, 32'h0000_0003);

        d5_write(32'hFFFF_FFFF, 4'hF);
        check_eq32("test3: dut5 clips to 5'b11111", rdata5, 32'h0000_001F);
        check_eq5 ("test3: dut5 pins clip to 5'b11111", pins5, 5'b11111);

        $display("[%8t ns] test3 (bits above WIDTH-1 clip) done", $time);

        /* ---- 4. byte-wise wstrb: WIDTH=5 still lives entirely in byte 0,
         *        so a write with wstrb byte 0 clear is a no-op even though
         *        wdata's low byte carries different bits. ---- */
        d5_write(32'h0000_0000, 4'b1110);      /* bytes 1-3 only, byte 0 excluded */
        check_eq5("test4: dut5 unchanged when wstrb[0]=0", pins5, 5'b11111);

        d5_write(32'h0000_0000, 4'b0001);      /* byte 0 -- takes effect */
        check_eq5("test4: dut5 cleared once wstrb[0]=1", pins5, 5'b00000);

        $display("[%8t ns] test4 (byte-wise wstrb) done", $time);

        /* ---- 5. sel=0 during a write attempt is a no-op ---- */
        d2_write(32'h0000_0000, 4'hF, 1'b0);   /* sel deasserted */
        check_eq32("test5: dut2 unchanged when sel=0", rdata2, 32'h0000_0003);

        $display("[%8t ns] test5 (sel=0 is a no-op) done", $time);

        /* ---- 6. SET / CLR / XOR aliases ---- */
        d5_write(32'h0000_0000, 4'hF);                       /* OUT = 0 */
        addr5 = 2'd1; d5_write(32'h0000_0005, 4'hF);         /* SET bits 0, 2 */
        check_eq5("test6: SET", pins5, 5'b00101);
        addr5 = 2'd1; d5_write(32'h0000_0002, 4'hF);         /* SET bit 1: 0 and 2 kept */
        check_eq5("test6: SET keeps the other bits", pins5, 5'b00111);
        addr5 = 2'd2; d5_write(32'h0000_0001, 4'hF);         /* CLR bit 0 */
        check_eq5("test6: CLR", pins5, 5'b00110);
        addr5 = 2'd3; d5_write(32'h0000_0003, 4'hF);         /* XOR bits 0, 1 */
        check_eq5("test6: XOR", pins5, 5'b00101);
        addr5 = 2'd1; d5_write(32'hFFFF_FFFF, 4'hF);         /* SET everything: clips */
        check_eq32("test6: SET clips and reads back as OUT", rdata5, 32'h0000_001F);
        addr5 = 2'd2; d5_write(32'h0000_00FF, 4'b1110);      /* byte 0 lane off: no-op */
        check_eq5("test6: CLR honours wstrb", pins5, 5'b11111);
        addr5 = 2'd0; d5_write(32'h0000_0008, 4'hF);         /* OUT replaces */
        check_eq5("test6: OUT still replaces", pins5, 5'b01000);
        addr5 = 2'd1; d5_write(32'h0000_0001, 4'hF);
        addr5 = 2'd0;
        sel5 = 1'b0;
        addr2 = 2'd3; d2_write(32'h0000_0001, 4'hF, 1'b1);   /* dut2 XOR, from 0b11 */
        check_eq32("test6: dut2 XOR", rdata2, 32'h0000_0002);
        addr2 = 2'd0;

        $display("[%8t ns] test6 (SET/CLR/XOR aliases) done", $time);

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
