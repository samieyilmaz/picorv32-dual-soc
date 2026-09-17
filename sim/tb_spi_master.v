/* Standalone functional test for rtl/spi_master.v.
 *
 * Same style as sim/tb_seg7.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump,
 * and stimulus synchronised to the DUT's internal state/edge_cnt/tick
 * registers, referenced hierarchically (same idea as tb_seg7's wait_phase
 * against dut.strobe/dut.digit).
 *
 * Checks:
 *   1. Reset values: DIV/CTRL/DATA read 0, spi_cs_n=1, spi_sck=0 (CPOL=0),
 *      spi_dc=0, spi_rst=0.
 *   2. DIV/CTRL byte-wise write/read-back; CTRL bits above [4:0] read 0
 *      regardless of what is written; a CTRL write with we[0]=0 is a no-op.
 *   3. CTRL.CS toggles spi_cs_n combinationally, no shift side effect;
 *      CTRL.DC/CTRL.RST drive spi_dc/spi_rst as plain, independent levels.
 *   4. A DATA write stalls (reg_data_wait) for exactly the 8-bit transfer
 *      (16 edges * (DIV+1) clocks each), never fewer, never more.
 *   5. Full-duplex transfer, all four {CPOL,CPHA} modes: a known TX byte's
 *      bits appear on spi_mosi MSB-first at the right point in each bit
 *      period, and a known bit pattern driven onto spi_miso is captured
 *      into the byte DATA reads back afterward -- the CPOL/CPHA edge table
 *      is the part most worth getting right here.
 *   6. SCK period: consecutive dut.tick pulses are exactly DIV+1 clocks
 *      apart while shifting, and spi_sck idles at CPOL between transfers.
 */

`timescale 1ns / 1ps

module tb_spi_master;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 2_000_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    reg  [3:0]  reg_div_we   = 4'b0;
    reg  [31:0] reg_div_di   = 32'b0;
    wire [31:0] reg_div_do;

    reg  [3:0]  reg_ctrl_we  = 4'b0;
    reg  [31:0] reg_ctrl_di  = 32'b0;
    wire [31:0] reg_ctrl_do;

    reg         reg_data_we  = 1'b0;
    reg  [31:0] reg_data_di  = 32'b0;
    wire [31:0] reg_data_do;
    wire        reg_data_wait;

    wire spi_sck, spi_mosi, spi_cs_n, spi_dc, spi_rst;
    reg  spi_miso = 1'b0;

    spi_master dut (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (reg_div_we), .reg_div_di (reg_div_di), .reg_div_do (reg_div_do),
        .reg_ctrl_we(reg_ctrl_we), .reg_ctrl_di(reg_ctrl_di), .reg_ctrl_do(reg_ctrl_do),

        .reg_data_we  (reg_data_we),
        .reg_data_di  (reg_data_di),
        .reg_data_do  (reg_data_do),
        .reg_data_wait(reg_data_wait),

        .spi_sck  (spi_sck),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .spi_cs_n (spi_cs_n),
        .spi_dc   (spi_dc),
        .spi_rst  (spi_rst)
    );

    /* MISO stimulus: preloaded byte, one bit shifted out MSB-first on every
     * sample edge -- mirrors a slave device that only changes its output
     * once per bit period. Driven with <=, so it is safe against the DUT's
     * own nonblocking sample of the pre-edge value on the same posedge. */
    reg [7:0] miso_shift = 8'h00;
    always @(posedge clk)
        if (dut.state == 2'd1 /* SHIFT */ && dut.tick && dut.is_sample_edge)
            miso_shift <= {miso_shift[6:0], 1'b0};
    always @* spi_miso = miso_shift[7];

    /* TX capture: record spi_mosi at every sample edge -- for both CPHA
     * values that is exactly the bit that was stable "on the wire" for
     * that bit period (CPHA=0: sampled before it next shifts; CPHA=1: just
     * shifted to the new bit this same edge). */
    reg [7:0] mosi_capture;
    always @(posedge clk)
        if (dut.state == 2'd1 && dut.tick && dut.is_sample_edge)
            mosi_capture <= {mosi_capture[6:0], spi_mosi};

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

    task check_eqint;
        input [255:0] label;
        input integer got;
        input integer want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                $display("  FAIL: %0s -- got %0d (expected %0d)", label, got, want);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- reset ---------------- */

    task do_reset;
        begin
            resetn = 1'b0;
            reg_div_we = 4'b0; reg_ctrl_we = 4'b0; reg_data_we = 1'b0;
            reg_div_di = 32'b0; reg_ctrl_di = 32'b0; reg_data_di = 32'b0;
            repeat (5) @(posedge clk);
            @(negedge clk);
            resetn = 1'b1;
            @(posedge clk);
        end
    endtask

    /* ---------------- single-cycle register writes ---------------- */

    task div_write;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            reg_div_di = d; reg_div_we = be;
            @(posedge clk);
            @(negedge clk);
            reg_div_we = 4'b0;
        end
    endtask

    task ctrl_write;
        input [31:0] d;
        input [3:0]  be;
        begin
            @(negedge clk);
            reg_ctrl_di = d; reg_ctrl_we = be;
            @(posedge clk);
            @(negedge clk);
            reg_ctrl_we = 4'b0;
        end
    endtask

    /* ---------------- blocking DATA transfer ----------------
     * Holds reg_data_we the way a stalled CPU write would, counting the
     * clocks reg_data_wait stays high, then samples reg_data_do on the
     * DONE cycle (the same cycle a real bus's mem_ready would first read
     * 1) before releasing reg_data_we, mirroring rtl/soc.v's uart_dat_sel
     * contract for the DATA register. */
    task spi_transfer;
        input  [7:0] tx;
        output [7:0] rx;
        output integer wait_cycles;
        begin
            wait_cycles = 0;
            @(negedge clk);
            reg_data_di = {24'b0, tx};
            reg_data_we = 1'b1;
            @(posedge clk); #1;
            while (reg_data_wait) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk); #1;
            end
            rx = reg_data_do[7:0];
            @(negedge clk);
            reg_data_we = 1'b0;
        end
    endtask

    reg [31:0] rd;
    reg [7:0]  rx;
    integer    wait_cycles;
    integer    mode;
    integer    tick_gap;

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_spi_master.vcd");
            $dumpvars(0, tb_spi_master);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        check_eq32("test1: DIV reads 0 at reset",  reg_div_do,  32'h0);
        check_eq32("test1: CTRL reads 0 at reset", reg_ctrl_do, 32'h0);
        check_eq8 ("test1: DATA reads 0 at reset", reg_data_do[7:0], 8'h00);
        check_eq1 ("test1: spi_cs_n deasserted at reset", spi_cs_n, 1'b1);
        check_eq1 ("test1: spi_sck idles low (CPOL=0) at reset", spi_sck, 1'b0);
        check_eq1 ("test1: spi_dc low at reset", spi_dc, 1'b0);
        check_eq1 ("test1: spi_rst low at reset", spi_rst, 1'b0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 2. DIV/CTRL byte-wise write/read-back ---- */
        div_write(32'hFFFF_FFFF, 4'hF);
        check_eq32("test2: DIV full write", reg_div_do, 32'hFFFF_FFFF);

        div_write(32'h0000_0003, 4'h1);           /* byte 0 only */
        check_eq32("test2: DIV byte0-only write", reg_div_do, 32'hFFFF_FF03);

        ctrl_write(32'hFFFF_FFFF, 4'h1);
        check_eq32("test2: CTRL write clips to [4:0]", reg_ctrl_do, 32'h0000_001F);

        ctrl_write(32'h0000_0000, 4'h0);           /* we[0]=0: no-op */
        check_eq32("test2: CTRL write ignored when we[0]=0", reg_ctrl_do, 32'h0000_001F);

        ctrl_write(32'h0000_0000, 4'h1);           /* clear back to 0 */
        check_eq32("test2: CTRL cleared", reg_ctrl_do, 32'h0000_0000);

        $display("[%8t ns] test2 (DIV/CTRL read-back) done", $time);

        /* ---- 3. CS bit drives spi_cs_n, no shift side effect ---- */
        ctrl_write(32'h0000_0004, 4'h1);           /* CS=1 */
        check_eq1("test3: CS=1 asserts spi_cs_n low", spi_cs_n, 1'b0);
        check_eqint("test3: CS write alone does not start a transfer",
                    dut.state, 0 /* IDLE */);

        ctrl_write(32'h0000_0000, 4'h1);           /* CS=0 */
        check_eq1("test3: CS=0 deasserts spi_cs_n", spi_cs_n, 1'b1);

        /* DC/RST: direct levels, no inversion, independent of CS. */
        ctrl_write(32'h0000_0008, 4'h1);           /* DC=1 */
        check_eq1("test3: DC=1 drives spi_dc high", spi_dc, 1'b1);
        check_eq1("test3: DC=1 leaves spi_rst low", spi_rst, 1'b0);

        ctrl_write(32'h0000_0010, 4'h1);           /* RST=1, DC=0 */
        check_eq1("test3: RST=1 drives spi_rst high", spi_rst, 1'b1);
        check_eq1("test3: RST=1 leaves spi_dc low", spi_dc, 1'b0);

        ctrl_write(32'h0000_0000, 4'h1);           /* clear both */
        check_eq1("test3: DC=0 after clear", spi_dc, 1'b0);
        check_eq1("test3: RST=0 after clear", spi_rst, 1'b0);

        $display("[%8t ns] test3 (CS/DC/RST bits) done", $time);

        /* ---- 4/5/6. transfers in all four SPI modes ---- */
        div_write(32'h0000_0002, 4'hF);            /* DIV=2 -> tick every 3 clocks */

        for (mode = 0; mode < 4; mode = mode + 1) begin
            ctrl_write({29'b0, 1'b0, mode[1], mode[0]}, 4'h1); /* CS=0, CPHA=mode[1], CPOL=mode[0] */

            check_eq1("test6: spi_sck idles at CPOL between transfers",
                      spi_sck, mode[0]);

            miso_shift = 8'hC3;                    /* 1100_0011, distinct from TX byte */
            mosi_capture = 8'h00;

            spi_transfer(8'hA5, rx, wait_cycles);   /* 1010_0101 */

            check_eqint("test4: DATA write stalls for the full 16-edge transfer",
                        wait_cycles, 16 * (2 + 1));
            check_eq8("test5: RX byte matches driven MISO pattern", rx, 8'hC3);
            check_eq8("test5: captured MOSI bits match TX byte", mosi_capture, 8'hA5);

            $display("[%8t ns] mode %0d (CPOL=%0d CPHA=%0d) transfer ok",
                      $time, mode, mode[0], mode[1]);
        end

        ctrl_write(32'h0000_0000, 4'h1);            /* CS=0, mode 0 */

        $display("[%8t ns] test4/5/6 (transfers, all modes) done", $time);

        /* ---- 6b. SCK tick spacing while shifting ---- */
        ctrl_write(32'h0000_0004, 4'h1);            /* CS=1, mode 0 */
        miso_shift = 8'h00;

        /* dut.tick is a plain wire off half_cnt/div, not a register: unlike
         * the reg_data_wait loop above (which wants the settled, post-edge
         * `state`), this has to sample it with no delay, so it still
         * reflects the pre-edge half_cnt that decided *this* edge -- a #1
         * here would instead see half_cnt already reset for the next
         * period and never see tick true at all. */
        fork
            begin
                @(posedge clk);
                while (!(dut.state == 2'd1 && dut.tick)) @(posedge clk);
                tick_gap = 0;
                @(posedge clk);
                while (!(dut.state == 2'd1 && dut.tick)) begin
                    tick_gap = tick_gap + 1;
                    @(posedge clk);
                end
            end
            spi_transfer(8'h00, rx, wait_cycles);
        join

        /* tick_gap counts the edges strictly *between* two tick edges
         * (having already consumed the edge right after the first tick
         * before the count starts), so a DIV+1-edge period reads back as
         * DIV here, not DIV+1 -- consistent with test4's wait_cycles check
         * above, which already confirms the full period independently. */
        check_eqint("test6b: consecutive ticks are DIV+1 clocks apart", tick_gap, 2);

        $display("[%8t ns] test6b (SCK tick spacing) done", $time);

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
