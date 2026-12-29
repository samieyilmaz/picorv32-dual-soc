/* Standalone functional test for rtl/i2c/i2c_master.v.
 *
 * Same style as sim/spi/tb_spi_master.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, and stimulus
 * synchronised to the DUT's internal state/op/bitcnt/tick registers,
 * referenced hierarchically (same idea tb_spi_master.v uses against
 * dut.state/dut.tick/dut.is_sample_edge).
 *
 * The I2C bus is open-drain: sda_bus/scl_bus below model the wired-AND
 * with an idealised always-present pull-up (`oe ? 0 : 1`), driven by
 * whichever of the DUT and the testbench's own "slave" stimulus asserts
 * oe on a given cycle -- same wired-AND idea board/basys3/top.v's real tri-state
 * assigns use, just without the physical rise-time delay a real pull-up
 * has (nothing here relies on it).
 *
 * Checks:
 *   1. Reset values: DIV/CTRL/DATA read 0, both lines released (oe=0).
 *   2. DIV byte-wise write/read-back, same shape as tb_spi_master's test2.
 *   3. CTRL.NACK write/read-back is immediate (no state-machine
 *      engagement); CTRL.RXACK is read-only and starts 0.
 *   4. START condition: blocks for exactly 3*(DIV+1) clocks, and the
 *      (scl_bus, sda_bus) pair at the end of each of the 3 phases matches
 *      the START sequence (SDA released while SCL stays as it was -- both
 *      high from an idle bus, the settle phase -- then SCL released with
 *      SDA stable high, then SDA driven low while SCL is still high: the
 *      START edge; the S_DONE park pulls SCL low afterward).
 *   5. STOP condition: same shape, the mirror-image sequence (both driven
 *      low, then SCL released high with SDA still low, then SDA released
 *      high while SCL is high).
 *   6. DATA write: blocks for exactly 9*2*(DIV+1) clocks (9 bits, 2
 *      phases each); the byte appears MSB-first on sda_bus at each bit's
 *      sample point; CTRL.RXACK reads back the slave's response, both an
 *      ACK and a NACK case.
 *   7. DATA read: same timing; a known byte driven by the simulated slave
 *      is captured MSB-first, and the master's own ACK/NACK on the 9th
 *      clock follows CTRL.NACK, checked directly on sda_bus.
 */

`timescale 1ns / 1ps

module tb_i2c_master;

    localparam integer CLK_PERIOD = 10;
    localparam integer TIMEOUT_NS = 2_000_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    reg  [3:0]  reg_div_we  = 4'b0;
    reg  [31:0] reg_div_di  = 32'b0;
    wire [31:0] reg_div_do;

    reg  [3:0]  reg_ctrl_we = 4'b0;
    reg  [31:0] reg_ctrl_di = 32'b0;
    wire [31:0] reg_ctrl_do;
    wire        reg_ctrl_wait;

    reg         reg_data_we = 1'b0;
    reg         reg_data_re = 1'b0;
    reg  [31:0] reg_data_di = 32'b0;
    wire [31:0] reg_data_do;
    wire        reg_data_wait;

    wire i2c_scl_oe, i2c_sda_oe;
    reg  i2c_sda_i;

    i2c_master dut (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (reg_div_we), .reg_div_di (reg_div_di), .reg_div_do (reg_div_do),

        .reg_ctrl_we   (reg_ctrl_we),
        .reg_ctrl_di   (reg_ctrl_di),
        .reg_ctrl_do   (reg_ctrl_do),
        .reg_ctrl_wait (reg_ctrl_wait),

        .reg_data_we   (reg_data_we),
        .reg_data_re   (reg_data_re),
        .reg_data_di   (reg_data_di),
        .reg_data_do   (reg_data_do),
        .reg_data_wait (reg_data_wait),

        .i2c_scl_oe (i2c_scl_oe),
        .i2c_sda_oe (i2c_sda_oe),
        .i2c_sda_i  (i2c_sda_i)
    );

    /* ---------------- open-drain bus model ---------------- */

    reg       slave_ack_response = 1'b0; /* 0 = ACK (drive low), 1 = NACK (release) */
    reg [7:0] slave_data_shift   = 8'h00; /* byte the "slave" presents on a READ op */
    reg       slave_sda_oe;

    wire scl_bus = i2c_scl_oe ? 1'b0 : 1'b1;
    wire sda_bus = (i2c_sda_oe || slave_sda_oe) ? 1'b0 : 1'b1;

    always @* i2c_sda_i = sda_bus;

    /* Drives the ACK/NACK bit (bitcnt==8) during a WRITE, or the 8 data
     * bits (bitcnt<8) during a READ -- the two cases a real slave would
     * ever assert SDA for, mirrored from rtl/i2c/i2c_master.v's own op/bitcnt
     * split. S_BIT_A=7, S_BIT_B=8 (rtl/i2c/i2c_master.v's state encoding). */
    always @* begin
        slave_sda_oe = 1'b0;
        if (dut.op == 2'd2 /* OP_WRITE */ && dut.bitcnt == 4'd8 &&
            (dut.state == 4'd7 || dut.state == 4'd8))
            slave_sda_oe = !slave_ack_response;
        else if (dut.op == 2'd3 /* OP_READ */ && dut.bitcnt < 4'd8 &&
                 (dut.state == 4'd7 || dut.state == 4'd8))
            slave_sda_oe = !slave_data_shift[7];
    end

    /* Shift the slave's READ byte one bit per sample point (S_BIT_B's
     * tick), same nonblocking-on-the-sample-edge idea as tb_spi_master's
     * miso_shift -- safe against the DUT's own nonblocking sample of the
     * pre-edge value on the same posedge. */
    always @(posedge clk)
        if (dut.op == 2'd3 && dut.state == 4'd8 && dut.tick && dut.bitcnt < 4'd8)
            slave_data_shift <= {slave_data_shift[6:0], 1'b0};

    /* TX capture for a WRITE op: record sda_bus (the DUT's own driven
     * level) at each data bit's sample point. */
    reg [7:0] tx_capture;
    always @(posedge clk)
        if (dut.op == 2'd2 && dut.state == 4'd8 && dut.tick && dut.bitcnt < 4'd8)
            tx_capture <= {tx_capture[6:0], sda_bus};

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
            reg_div_we = 4'b0; reg_ctrl_we = 4'b0;
            reg_data_we = 1'b0; reg_data_re = 1'b0;
            reg_div_di = 32'b0; reg_ctrl_di = 32'b0; reg_data_di = 32'b0;
            slave_ack_response = 1'b0;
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

    /* A plain CTRL write (NACK bit only, no START/STOP) -- single cycle,
     * reg_ctrl_wait must stay low throughout. */
    task ctrl_write_plain;
        input [31:0] d;
        begin
            @(negedge clk);
            reg_ctrl_di = d; reg_ctrl_we = 4'h1;
            @(posedge clk); #1;
            check_eq1("ctrl_write_plain: no wait for a NACK-only write", reg_ctrl_wait, 1'b0);
            @(negedge clk);
            reg_ctrl_we = 4'b0;
        end
    endtask

    /* ---------------- blocking CTRL pulse (START or STOP) ----------------
     * Holds reg_ctrl_we/di the way a stalled CPU write would, counting the
     * clocks reg_ctrl_wait stays high -- mirrors tb_spi_master's
     * spi_transfer task for rtl/soc/soc.v's reg_ctrl_wait contract. */
    task ctrl_pulse;
        input  [31:0] d;
        output integer wait_cycles;
        begin
            wait_cycles = 0;
            @(negedge clk);
            reg_ctrl_di = d; reg_ctrl_we = 4'h1;
            @(posedge clk); #1;
            while (reg_ctrl_wait) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk); #1;
            end
            @(negedge clk);
            reg_ctrl_we = 4'b0;
        end
    endtask

    /* ---------------- blocking DATA byte write/read ---------------- */

    task data_write_byte;
        input  [7:0] tx;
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
            @(negedge clk);
            reg_data_we = 1'b0;
        end
    endtask

    task data_read_byte;
        output [7:0] rx;
        output integer wait_cycles;
        begin
            wait_cycles = 0;
            @(negedge clk);
            reg_data_re = 1'b1;
            @(posedge clk); #1;
            while (reg_data_wait) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk); #1;
            end
            rx = reg_data_do[7:0];
            @(negedge clk);
            reg_data_re = 1'b0;
        end
    endtask

    reg [31:0] rd;
    reg [7:0]  rx;
    integer    wait_cycles;
    integer    div_val;

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_i2c_master.vcd");
            $dumpvars(0, tb_i2c_master);
        end

        /* ---- 1. reset values ---- */
        do_reset;
        $display("[%8t ns] reset released", $time);

        check_eq32("test1: DIV reads 0 at reset",  reg_div_do,  32'h0);
        check_eq32("test1: CTRL reads 0 at reset", reg_ctrl_do, 32'h0);
        check_eq8 ("test1: DATA reads 0 at reset", reg_data_do[7:0], 8'h00);
        check_eq1 ("test1: SCL released at reset", i2c_scl_oe, 1'b0);
        check_eq1 ("test1: SDA released at reset", i2c_sda_oe, 1'b0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 2. DIV byte-wise write/read-back ---- */
        div_val = 2;                                /* tick every 3 clocks */
        div_write(32'hFFFF_FFFF, 4'hF);
        check_eq32("test2: DIV full write", reg_div_do, 32'hFFFF_FFFF);

        div_write(div_val, 4'h1);                   /* byte 0 only */
        check_eq32("test2: DIV byte0-only write", reg_div_do, {24'hFFFFFF, div_val[7:0]});

        /* Test 2 leaves DIV at 0xFFFFFF02 (full write, then byte 0 only). The
         * state-machine tests below need the small divider div_val names, or
         * each phase would wait ~4 billion clocks, so rewrite all four bytes. */
        div_write(div_val, 4'hF);

        $display("[%8t ns] test2 (DIV read-back) done", $time);

        /* ---- 3. CTRL.NACK immediate, CTRL.RXACK read-only ---- */
        ctrl_write_plain(32'h0000_0004);            /* NACK=1 */
        check_eq32("test3: CTRL.NACK set, RXACK still 0", reg_ctrl_do, 32'h0000_0004);
        check_eqint("test3: NACK-only write never engages the state machine",
                    dut.state, 0 /* S_IDLE */);

        ctrl_write_plain(32'h0000_0000);            /* NACK=0 */
        check_eq32("test3: CTRL cleared", reg_ctrl_do, 32'h0000_0000);

        $display("[%8t ns] test3 (CTRL.NACK) done", $time);

        /* ---- 4. START condition ---- */
        fork
            begin
                @(posedge clk);
                while (dut.state != 4'd1 /* S_START_A */) @(posedge clk);
                #1;
                check_eq1("test4: START_A releases both lines", scl_bus, 1'b1);
                check_eq1("test4: START_A releases both lines (sda)", sda_bus, 1'b1);
                while (dut.state != 4'd2 /* S_START_B */) @(posedge clk);
                #1;
                check_eq1("test4: START_B: SCL released", scl_bus, 1'b1);
                check_eq1("test4: START_B: SDA still released -- settle high", sda_bus, 1'b1);
                while (dut.state != 4'd3 /* S_START_C */) @(posedge clk);
                #1;
                check_eq1("test4: START_C: SCL still high", scl_bus, 1'b1);
                check_eq1("test4: START_C: SDA driven low -- the START edge", sda_bus, 1'b0);
            end
            ctrl_pulse(32'h0000_0001 /* START */, wait_cycles);
        join

        check_eqint("test4: START blocks for exactly 3*(DIV+1) clocks",
                    wait_cycles, 3 * (div_val + 1));
        /* ctrl_pulse returns while the DUT is still in S_DONE (reg_ctrl_wait
         * drops there); S_DONE -> S_IDLE and the bus_open update land one
         * clock later, so let that clock pass before looking. */
        @(posedge clk); #1;
        check_eqint("test4: back in IDLE afterward", dut.state, 0);

        $display("[%8t ns] test4 (START condition) done", $time);

        /* ---- 5. STOP condition ---- */
        fork
            begin
                @(posedge clk);
                while (dut.state != 4'd4 /* S_STOP_A */) @(posedge clk);
                #1;
                check_eq1("test5: STOP_A drives both lines low", scl_bus, 1'b0);
                check_eq1("test5: STOP_A drives both lines low (sda)", sda_bus, 1'b0);
                while (dut.state != 4'd5 /* S_STOP_B */) @(posedge clk);
                #1;
                check_eq1("test5: STOP_B: SCL released high", scl_bus, 1'b1);
                check_eq1("test5: STOP_B: SDA still low", sda_bus, 1'b0);
                while (dut.state != 4'd6 /* S_STOP_C */) @(posedge clk);
                #1;
                check_eq1("test5: STOP_C: SCL still high", scl_bus, 1'b1);
                check_eq1("test5: STOP_C: SDA released -- the STOP edge", sda_bus, 1'b1);
            end
            ctrl_pulse(32'h0000_0002 /* STOP */, wait_cycles);
        join

        check_eqint("test5: STOP blocks for exactly 3*(DIV+1) clocks",
                    wait_cycles, 3 * (div_val + 1));

        $display("[%8t ns] test5 (STOP condition) done", $time);

        /* ---- 6. DATA write: ACK and NACK cases ---- */
        slave_ack_response = 1'b0;                  /* ACK */
        tx_capture = 8'h00;
        data_write_byte(8'hA5, wait_cycles);         /* 1010_0101 */

        check_eqint("test6: DATA write stalls for the full 9-bit exchange",
                    wait_cycles, 9 * 2 * (div_val + 1));
        check_eq8("test6: TX byte appears MSB-first on the bus", tx_capture, 8'hA5);
        check_eq1("test6: CTRL.RXACK=0 after a slave ACK",
                  (reg_ctrl_do[3]), 1'b0);

        slave_ack_response = 1'b1;                  /* NACK */
        data_write_byte(8'h3C, wait_cycles);
        check_eq1("test6: CTRL.RXACK=1 after a slave NACK",
                  (reg_ctrl_do[3]), 1'b1);
        slave_ack_response = 1'b0;

        $display("[%8t ns] test6 (DATA write, ACK/NACK) done", $time);

        /* ---- 7. DATA read: ACK and NACK on the 9th clock ---- */
        slave_data_shift = 8'hC3;                    /* 1100_0011 */
        ctrl_write_plain(32'h0000_0000);             /* NACK=0 -> master ACKs */

        fork
            begin
                @(posedge clk);
                while (!(dut.op == 2'd3 && dut.bitcnt == 4'd8 &&
                         (dut.state == 4'd7 || dut.state == 4'd8))) @(posedge clk);
                #1;
                check_eq1("test7: master drives ACK (sda low) on the 9th clock", sda_bus, 1'b0);
            end
            data_read_byte(rx, wait_cycles);
        join

        check_eqint("test7: DATA read stalls for the full 9-bit exchange",
                    wait_cycles, 9 * 2 * (div_val + 1));
        check_eq8("test7: RX byte matches the driven pattern, MSB-first", rx, 8'hC3);

        slave_data_shift = 8'h5A;                    /* 0101_1010 */
        ctrl_write_plain(32'h0000_0004);              /* NACK=1 -> master NACKs */

        fork
            begin
                @(posedge clk);
                while (!(dut.op == 2'd3 && dut.bitcnt == 4'd8 &&
                         (dut.state == 4'd7 || dut.state == 4'd8))) @(posedge clk);
                #1;
                check_eq1("test7: master drives NACK (sda released) on the 9th clock", sda_bus, 1'b1);
            end
            data_read_byte(rx, wait_cycles);
        join

        check_eq8("test7: RX byte (NACK case) matches the driven pattern", rx, 8'h5A);

        $display("[%8t ns] test7 (DATA read, ACK/NACK) done", $time);

        /* ---- 8. no SCL/SDA glitch between two DATA writes under one open
         * transaction (regression: an mcp4725-style multi-byte write --
         * address, then two more DATA writes, no STOP in between -- passes
         * back through S_IDLE between each byte; S_IDLE must stay parked
         * there rather than release, or a real device can latch the
         * resulting glitch as a spurious extra clock edge). ---- */
        slave_ack_response = 1'b0;                   /* ACK both writes */

        ctrl_pulse(32'h0000_0001 /* START */, wait_cycles);
        /* ctrl_pulse returns while the DUT is still in S_DONE (reg_ctrl_wait
         * drops there); S_DONE -> S_IDLE and the bus_open update land one
         * clock later, so let that clock pass before looking. */
        @(posedge clk); #1;
        check_eq1("test8: bus_open set once START completes", dut.bus_open, 1'b1);

        data_write_byte(8'h11, wait_cycles);

        /* data_write_byte() leaves reg_data_we low at a negedge with
         * dut.state still S_DONE (unchanged since the posedge that
         * observed it); one more posedge lets S_DONE -> S_IDLE settle
         * before the next write starts. */
        @(posedge clk); #1;
        check_eqint("test8: state is IDLE between the two writes", dut.state, 0 /* S_IDLE */);
        check_eq1("test8: SCL stays parked (no glitch) between writes", i2c_scl_oe, 1'b1);
        check_eq1("test8: SDA stays parked (no glitch) between writes", i2c_sda_oe, 1'b1);

        data_write_byte(8'h22, wait_cycles);

        ctrl_pulse(32'h0000_0002 /* STOP */, wait_cycles);
        /* ctrl_pulse returns while the DUT is still in S_DONE (reg_ctrl_wait
         * drops there); S_DONE -> S_IDLE and the bus_open update land one
         * clock later, so let that clock pass before looking. */
        @(posedge clk); #1;
        check_eq1("test8: bus_open cleared once STOP completes", dut.bus_open, 1'b0);

        $display("[%8t ns] test8 (no glitch between consecutive DATA writes) done", $time);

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
