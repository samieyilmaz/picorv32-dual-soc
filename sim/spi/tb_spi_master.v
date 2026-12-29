/* Standalone functional test for rtl/spi/spi_master.v.
 *
 * Same style as sim/seg7/tb_seg7.v: an `errors` counter, a summary with
 * RESULT: PASS / RESULT: FAIL (n error(s)), $finish, optional +vcd dump,
 * and stimulus synchronised to the DUT's internal state/edge_cnt/tick
 * registers, referenced hierarchically (same idea as tb_seg7's wait_phase
 * against dut.strobe/dut.digit).
 *
 * Checks:
 *   1. Reset values: DIV/CTRL/DATA read 0, spi_cs_n=1, spi_sck=0 (CPOL=0).
 *   2. DIV/CTRL byte-wise write/read-back; CTRL bits above [2:0] read 0
 *      regardless of what is written; a CTRL write with we[0]=0 is a no-op.
 *   3. CTRL.CS toggles spi_cs_n combinationally, no shift side effect.
 *      (A display's DC/RST control pins used to live as extra CTRL bits
 *      here; they are plain GPIO now, exercised by sim/gpio/tb_gpio.v
 *      instead -- see rtl/gpio/gpio.v.)
 *   4. A DATA write stalls (reg_data_wait) for exactly the 8-bit transfer
 *      (16 edges * (DIV+1) clocks each), never fewer, never more.
 *   5. Full-duplex transfer, all four {CPOL,CPHA} modes: a known TX byte's
 *      bits appear on spi_mosi MSB-first at the right point in each bit
 *      period, and a known bit pattern driven onto spi_miso is captured
 *      into the byte DATA reads back afterward -- the CPOL/CPHA edge table
 *      is the part most worth getting right here.
 *   6. SCK period: consecutive dut.tick pulses are exactly DIV+1 clocks
 *      apart while shifting, and spi_sck idles at CPOL between transfers.
 *   7. STATUS reads 0 at reset.
 *   8. The byte path (DATA) never touches the RX FIFO: its response stays
 *      in rx_sr, a DATA read there is the rx_sr fallback and pops nothing.
 *   9. TXW queues 4 bytes that reach the wire MSB-first with no SCK gap
 *      between them (seamless FIFO drain), the responses queue into the
 *      RX FIFO in receive order, and an RXW against an empty FIFO blocks.
 *  10. RXN clocks N dummy bytes into the RX FIFO; RXW pops them 4 at a
 *      time in receive order; the engine goes idle when the count drains.
 *  11. An RXN write clears the RX FIFO (stale bytes are unreadable as the
 *      new payload), and a sub-word tail drains through DATA reads.
 *  12. Consecutive TXW writes chain into one unbroken wire stream.
 *  14. Seamless TXW in SPI mode 3 (the display's): every byte latches intact at
 *      the sampling edge, i.e. the next byte's first bit does not move MOSI on
 *      the edge the last bit is latched on. A monitor over every test checks the
 *      same rule for all four modes: MOSI never changes in the same clock as a
 *      sampling edge of SCK.
 *  13. RXN backpressure: with nobody popping, the engine stops at a full RX
 *      FIFO (32 queued, 32 still owed) instead of dropping bytes, and a late
 *      consumer then receives all 64 in order. (Words are memory order, first
 *      byte in [7:0], checked in tests 9, 10 and 13.)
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
    reg         reg_data_re  = 1'b0;
    reg  [31:0] reg_data_di  = 32'b0;
    wire [31:0] reg_data_do;
    wire        reg_data_wait;

    wire [31:0] reg_stat_do;

    reg  [3:0]  reg_txw_we   = 4'b0;
    reg  [31:0] reg_txw_di   = 32'b0;
    wire [31:0] reg_txw_do;
    wire        reg_txw_wait;

    reg  [3:0]  reg_rxn_we   = 4'b0;
    reg  [31:0] reg_rxn_di   = 32'b0;
    wire [31:0] reg_rxn_do;

    reg         reg_rxw_re   = 1'b0;
    wire [31:0] reg_rxw_do;
    wire        reg_rxw_wait;

    wire spi_sck, spi_mosi, spi_cs_n;
    reg  spi_miso = 1'b0;

    spi_master dut (
        .clk    (clk),
        .resetn (resetn),

        .reg_div_we (reg_div_we), .reg_div_di (reg_div_di), .reg_div_do (reg_div_do),
        .reg_ctrl_we(reg_ctrl_we), .reg_ctrl_di(reg_ctrl_di), .reg_ctrl_do(reg_ctrl_do),

        .reg_data_we  (reg_data_we),
        .reg_data_re  (reg_data_re),
        .reg_data_di  (reg_data_di),
        .reg_data_do  (reg_data_do),
        .reg_data_wait(reg_data_wait),

        .reg_stat_do(reg_stat_do),

        .reg_txw_we(reg_txw_we), .reg_txw_di(reg_txw_di),
        .reg_txw_do(reg_txw_do), .reg_txw_wait(reg_txw_wait),

        .reg_rxn_we(reg_rxn_we), .reg_rxn_di(reg_rxn_di), .reg_rxn_do(reg_rxn_do),

        .reg_rxw_re(reg_rxw_re), .reg_rxw_do(reg_rxw_do), .reg_rxw_wait(reg_rxw_wait),

        .spi_sck  (spi_sck),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .spi_cs_n (spi_cs_n)
    );

    /* MISO stimulus: preloaded byte, one bit shifted out MSB-first on every
     * sample edge -- mirrors a slave device that only changes its output
     * once per bit period. Driven with <=, so it is safe against the DUT's
     * own nonblocking sample of the pre-edge value on the same posedge.
     * miso_hold switches to a second, proper 8-bit-per-byte slave model for
     * the burst tests: each FIFO-sourced byte (cur_fifo) gets its own byte
     * from a 4-entry pattern (11/22/33/44), so the RX pop ORDER is
     * observable in an RXW word. Sample index within the byte is
     * edge_cnt[3:1]: mode 0's sample edges are the even edges 0,2..14, and
     * the DUT samples the pre-edge edge_cnt, so this maps 0..7 onto the
     * byte's eight samples MSB-first. (Burst tests run mode 0 only.) */
    reg [7:0] miso_shift = 8'h00;
    reg       miso_hold  = 1'b0;
    reg [1:0] fifo_byte_idx = 2'b0;
    always @(posedge clk)
        if (dut.state == 2'd1 /* SHIFT */ && dut.tick && dut.is_sample_edge)
            miso_shift <= {miso_shift[6:0], 1'b0};
    wire [7:0] burst_byte = (fifo_byte_idx == 2'd0) ? 8'h11 :
                            (fifo_byte_idx == 2'd1) ? 8'h22 :
                            (fifo_byte_idx == 2'd2) ? 8'h33 : 8'h44;
    wire [2:0] burst_bit  = 3'd7 - dut.edge_cnt[3:1];
    always @* spi_miso = miso_hold ? burst_byte[burst_bit] : miso_shift[7];
    always @(posedge clk)
        if (dut.state == 2'd1 && dut.tick && dut.cur_fifo && dut.edge_cnt == 4'd15)
            fifo_byte_idx <= fifo_byte_idx + 1'b1;

    /* TX capture: record spi_mosi at every sample edge -- for both CPHA
     * values that is exactly the bit that was stable "on the wire" for
     * that bit period (CPHA=0: sampled before it next shifts; CPHA=1: just
     * shifted to the new bit this same edge). */
    reg [7:0] mosi_capture;
    always @(posedge clk)
        if (dut.state == 2'd1 && dut.tick && dut.is_sample_edge)
            mosi_capture <= {mosi_capture[6:0], spi_mosi};

    /* Burst capture: the same, but only for FIFO-sourced bytes (cur_fifo),
     * into a wide shift register -- a TXW of 4 bytes shows up as its word
     * MSB-first in the top 32 bits, and consecutive TXWs chain seamlessly
     * into one unbroken stream. wire_bits counts how many edges landed. */
    reg [63:0] wire_capture;
    reg [7:0]  wire_bits;
    always @(posedge clk)
        if (dut.state == 2'd1 && dut.tick && dut.is_sample_edge && dut.cur_fifo) begin
            wire_capture <= {wire_capture[62:0], spi_mosi};
            wire_bits    <= wire_bits + 1'b1;
        end

    /* Hold monitor: MOSI must never change in the same clock as a SAMPLING edge
     * of SCK -- the edge on which the far end latches it. A device needs the bit
     * to stay put for some time after that edge (a display panel typically
     * 10 ns, half a clock here), and at the same clock it is not a matter of
     * margin but of which of two outputs the pad delays happen to favour. The
     * sampling edge goes to the level ~(CPOL ^ CPHA): rising in modes 0 and 3,
     * falling in modes 1 and 2. A change one clock LATER is the legitimate
     * shift edge (at DIV=0 the half period IS one clock) and is not flagged.
     * Always on, in every test, every mode; checked at the end. */
    reg     hold_sck_p = 1'b0, hold_mosi_p = 1'b0;
    integer hold_viol = 0;
    always @(posedge clk) if (resetn) begin
        if (spi_sck !== hold_sck_p && spi_sck === ~(dut.ctrl[0] ^ dut.ctrl[1]) &&
            spi_mosi !== hold_mosi_p)
            hold_viol = hold_viol + 1;
        hold_sck_p <= spi_sck;
        hold_mosi_p <= spi_mosi;
    end

    /* Mode-3 wire capture for the burst test: the bit a panel would latch, read
     * with a plain @(posedge spi_sck) -- if MOSI moves on that edge this sees the
     * new value, which is what makes the test sensitive to the bug. */
    reg [63:0] cap3 = 64'b0;
    integer    cap3_n = 0;
    always @(posedge spi_sck) if (!spi_cs_n && dut.ctrl[1:0] == 2'b11) begin
        cap3   <= {cap3[62:0], spi_mosi};
        cap3_n <= cap3_n + 1;
    end

    /* SCK gap monitor: longest run of clocks with spi_sck static while the
     * engine is off IDLE. At DIV=0 SCK toggles every 2 clocks, so a healthy
     * seamless burst peaks at 2; a DONE+IDLE gap between FIFO bytes would
     * push it to 4. Reset (sck_static_max = 0) before the run to measure. */
    reg     sck_prev = 1'b0;
    integer sck_static = 0;
    integer sck_static_max = 0;
    always @(posedge clk) begin
        if (dut.state != 2'd0) begin
            if (spi_sck === sck_prev) sck_static = sck_static + 1;
            else                      sck_static = 0;
            sck_prev = spi_sck;
            if (sck_static > sck_static_max) sck_static_max = sck_static;
        end
    end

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
            reg_data_re = 1'b0; reg_txw_we = 4'b0; reg_rxn_we = 4'b0; reg_rxw_re = 1'b0;
            reg_div_di = 32'b0; reg_ctrl_di = 32'b0; reg_data_di = 32'b0;
            wire_capture = 64'b0; wire_bits = 8'b0;
            fifo_byte_idx = 2'b0;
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
     * 1) before releasing reg_data_we, mirroring rtl/soc/soc.v's uart_dat_sel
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

    /* ---------------- burst-path tasks ----------------
     * Same contract as spi_transfer above: hold the strobe the way a stalled
     * bus transaction would, count the clocks the wait line stays high,
     * sample the read data on the fire cycle, release. RXN and STATUS have
     * no wait states (count not checked -- 0 by construction), so their
     * tasks are plain single-cycle accesses. */

    task txw_write;
        input  [31:0] w;
        output integer wait_cycles;
        begin
            wait_cycles = 0;
            @(negedge clk);
            reg_txw_di = w; reg_txw_we = 4'hF;
            @(posedge clk); #1;
            while (reg_txw_wait) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk); #1;
            end
            @(negedge clk);
            reg_txw_we = 4'b0;
        end
    endtask

    task rxn_write;
        input [15:0] n;
        begin
            @(negedge clk);
            reg_rxn_di = {16'b0, n}; reg_rxn_we = 4'hF;
            @(posedge clk);
            @(negedge clk);
            reg_rxn_we = 4'b0;
        end
    endtask

    task rxw_read;
        output [31:0] w;
        output integer wait_cycles;
        begin
            wait_cycles = 0;
            @(negedge clk);
            reg_rxw_re = 1'b1;
            @(posedge clk); #1;
            /* Bounded: an RXW the engine can never satisfy (bytes lost
             * upstream) must fail a check, not hang the whole run. 20000
             * clocks is ~100x the longest legitimate wait here. */
            while (reg_rxw_wait && wait_cycles < 20000) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk); #1;
            end
            w = reg_rxw_wait ? 32'hDEAD_DEAD : reg_rxw_do;
            @(negedge clk);
            reg_rxw_re = 1'b0;
        end
    endtask

    /* DATA read through the new read strobe -- the byte path's own pop, so
     * the burst tests can drain a FIFO with DATA and prove a burst byte's
     * journey ends there. A byte-path read-back (FIFO empty) goes through
     * the rx_sr fallback and pops nothing. */
    task data_read;
        output [7:0] b;
        begin
            @(negedge clk);
            reg_data_re = 1'b1;
            @(posedge clk);
            b = reg_data_do[7:0];
            @(negedge clk);
            reg_data_re = 1'b0;
        end
    endtask

    /* Drain the engine: poll STATUS until busy clears (bounded). */
    task wait_idle;
        input [31:0] max_polls;
        begin
            wait_cycles = 0;
            while (reg_stat_do[0] && wait_cycles < max_polls) begin
                wait_cycles = wait_cycles + 1;
                @(posedge clk);
            end
        end
    endtask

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
        check_eq32("test7: STATUS reads 0 at reset (idle engine, empty FIFOs)",
                   reg_stat_do, 32'h0);

        $display("[%8t ns] test1 (reset values) done", $time);

        /* ---- 2. DIV/CTRL byte-wise write/read-back ---- */
        div_write(32'hFFFF_FFFF, 4'hF);
        check_eq32("test2: DIV full write", reg_div_do, 32'hFFFF_FFFF);

        div_write(32'h0000_0003, 4'h1);           /* byte 0 only */
        check_eq32("test2: DIV byte0-only write", reg_div_do, 32'hFFFF_FF03);

        ctrl_write(32'hFFFF_FFFF, 4'h1);
        check_eq32("test2: CTRL write clips to [2:0]", reg_ctrl_do, 32'h0000_0007);

        ctrl_write(32'h0000_0000, 4'h0);           /* we[0]=0: no-op */
        check_eq32("test2: CTRL write ignored when we[0]=0", reg_ctrl_do, 32'h0000_0007);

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

        $display("[%8t ns] test3 (CS bit) done", $time);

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

        /* ---- 7. the byte path stays out of the FIFO ----
         * A DATA-write byte's response must never enter the RX FIFO: the
         * command path's read-back comes through rx_sr alone, and if it
         * leaked into the FIFO every burst RXW would start on stale
         * command-response garbage. DATA's read strobe (data_read) pops
         * when the FIFO has a byte and falls back to rx_sr when it has
         * not -- so both reads below must return the same byte AND leave
         * the RX count at 0. */
        miso_shift = 8'hC3;
        spi_transfer(8'h5A, rx, wait_cycles);
        check_eq32("test8: byte-path response does not enter the FIFO",
                   reg_stat_do & 32'h00FF_0000, 32'h0);
        data_read(rx);
        check_eq8("test8: DATA read falls back to rx_sr when FIFO empty", rx, 8'hC3);
        check_eq32("test8: fallback read pops nothing",
                   reg_stat_do & 32'h00FF_0000, 32'h0);

        $display("[%8t ns] test8 (byte path out of the FIFO) done", $time);

        /* ---- 9. TXW burst: wire order, seamless clocking, FIFO sink ----
         * DIV=0 (16 clocks/byte) from here on, CS asserted, MISO held to
         * the per-byte pattern so the RX order is observable. One TXW of
         * 4 bytes: the 32 captured MOSI bits must be the word MSB-first
         * (byte0 = most significant, the order the wire sees), the SCK
         * monitor must show no DONE+IDLE gap between bytes, the received
         * bytes must queue into the FIFO in receive order (first byte in
         * the low byte of the first RXW word), and STATUS must report
         * busy while the engine drains. */
        div_write(32'h0000_0000, 4'hF);
        ctrl_write(32'h0000_0004, 4'h1);           /* CS=1, mode 0 */
        miso_hold = 1'b1;

        wire_capture = 64'b0; wire_bits = 8'b0;
        sck_static_max = 0;
        txw_write(32'hDDCC_BBAA, wait_cycles);
        check_eq1("test9: busy while the engine drains a queued TXW",
                  reg_stat_do[0], 1'b1);
        wait_idle(1000);
        check_eqint("test9: 4 bytes took exactly 32 sample edges", wire_bits, 32);
        /* The wire sees wdata[7:0] first (memory order): AA, BB, CC, DD.
         * After 32 capture edges the first edge sits at bit 31, so the
         * low half of the shift register holds the whole word, first
         * byte in its top byte. */
        check_eq32("test9: TXW bytes reach the wire in memory order (byte0 first)",
                   wire_capture[31:0], 32'hAABB_CCDD);
        check_eqint("test9: SCK never gaps between FIFO bytes",
                    sck_static_max <= 2 ? 0 : 1, 0);
        rxw_read(rd, wait_cycles);
        /* Received bytes 11,22,33,44 in time order; RXW is memory order
         * like TXW, first byte in [7:0], so the word reads 0x44332211. */
        check_eq32("test9: TXW-burst responses queue into the RX FIFO in order",
                   rd, 32'h4433_2211);
        check_eqint("test9: an RXW against an empty FIFO blocks (backpressure)",
                    wait_cycles > 0 ? 1 : 0, 1);
        check_eq32("test9: TX FIFO drained and RX FIFO empty after one RXW",
                   reg_stat_do & 32'h00FF_FF00, 32'h0);

        $display("[%8t ns] test9 (TXW burst) done", $time);

        /* ---- 10. RXN burst: count, RXW order, drain ---- */
        wire_capture = 64'b0; wire_bits = 8'b0;
        rxn_write(16'd8);
        rxw_read(rd, wait_cycles);
        check_eq32("test10: RXN dummy bytes receive the card pattern, in order",
                   rd, 32'h4433_2211);
        rxw_read(rd, wait_cycles);
        check_eq32("test10: second RXW word follows the first", rd, 32'h4433_2211);
        check_eqint("test10: 8 RXN bytes = 64 sample edges", wire_bits, 64);
        wait_idle(1000);
        check_eq32("test10: RXN count exhausted leaves the engine idle",
                   reg_stat_do & 32'h00FF_FF01, 32'h0);

        $display("[%8t ns] test10 (RXN burst) done", $time);

        /* ---- 11. RXN clears the FIFO; DATA pops the rest ----
         * A stale byte queued before an RXN must never be readable as the
         * new stream's payload, and a stream shorter than one RXW word
         * (the SD block's trailing 2-byte CRC) must be drainable with
         * byte-path DATA reads instead of a fourth RXW that would block
         * forever. fifo_byte_idx starts at 2 here (mod 4 wraps), so the
         * discarded RXN's bytes are 33/44, the kept RXN's are 11/22 --
         * the pops must show the KEPT pattern, proving the clear. */
        fifo_byte_idx = 2'd2;
        rxn_write(16'd2);
        wait_idle(1000);                           /* discard these two */
        rxn_write(16'd2);
        wait_idle(1000);
        data_read(rx);
        check_eq8("test11: RXN clear drops previously queued bytes", rx, 8'h11);
        data_read(rx);
        check_eq8("test11: second DATA read pops the next FIFO byte", rx, 8'h22);
        check_eq32("test11: stream fully drained",
                   reg_stat_do & 32'h00FF_FF01, 32'h0);

        $display("[%8t ns] test11 (RXN clear + DATA pops) done", $time);

        /* ---- 12. consecutive TXWs chain seamlessly ----
         * The display pattern: TXW after TXW with the engine never going
         * idle between them -- the second write's bytes must continue the
         * first's stream with no DONE/IDLE gap anywhere. */
        wire_capture = 64'b0; wire_bits = 8'b0;
        sck_static_max = 0;
        txw_write(32'h1122_3344, wait_cycles);
        txw_write(32'h5566_7788, wait_cycles);
        wait_idle(1000);
        check_eqint("test12: 8 queued bytes = 64 sample edges", wire_bits, 64);
        /* First TXW's bytes 44/33/22/11 fill the top half of the capture,
         * the second's 88/77/66/55 the bottom half -- first byte of each
         * word in its own word's top byte. */
        check_eq32("test12: first TXW's word on the wire, byte0 first",
                   wire_capture[63:32], 32'h4433_2211);
        check_eq32("test12: second TXW's word follows it unbroken",
                   wire_capture[31:0], 32'h8877_6655);
        check_eqint("test12: SCK never gaps across a TXW boundary",
                    sck_static_max <= 2 ? 0 : 1, 0);

        $display("[%8t ns] test12 (consecutive TXWs) done", $time);

        /* ---- 13. RXN backpressure: a slow consumer loses nothing ----
         * The real consumer is a CPU that stalls now and then (a flash
         * cache miss costs hundreds of clocks, an interrupt more), while
         * the engine clocks a byte every 16. With a 32-byte RX FIFO a
         * stall of ~512 clocks overflows it, and an engine that keeps
         * counting RXN down while dropping the bytes leaves the consumer
         * waiting forever for bytes that no longer exist -- on the board
         * that was an SD block read hanging at an arbitrary word (64 on
         * one run, 96 on the next), with the engine idle, its RXN count at
         * 0 and one byte left in the FIFO. So the engine must STOP when
         * the FIFO is full and resume as the consumer pops.
         *
         * 64 bytes need 1024 clocks; waiting 3x that with nobody popping
         * must leave exactly 32 bytes queued, 32 still owed by RXN, the
         * engine parked (but STATUS still busy, bytes are pending), and
         * then 16 RXW pops must deliver all 64 bytes in order. */
        fifo_byte_idx = 2'd0;
        rxn_write(16'd64);
        repeat (64 * 16 * 3) @(posedge clk);
        check_eq32("test13: a stalled consumer leaves the RX FIFO full, nothing dropped",
                   (reg_stat_do >> 16) & 32'h3F, 32'd32);
        check_eq32("test13: ...and the other 32 bytes are still owed by RXN",
                   reg_rxn_do, 32'd32);
        check_eq1 ("test13: ...the engine is parked, not shifting", dut.state == 2'd0, 1'b1);
        check_eq1 ("test13: ...and STATUS still says busy (RXN pending)", reg_stat_do[0], 1'b1);
        begin : t13_pops
            integer k, late;
            late = 0;
            for (k = 0; k < 16; k = k + 1) begin
                rxw_read(rd, wait_cycles);
                if (rd !== 32'h4433_2211) begin
                    late = late + 1;
                    if (late <= 2)
                        $display("  FAIL: test13 word %0d = 0x%08x (expected 0x44332211, waited %0d)",
                                 k, rd, wait_cycles);
                end
            end
            checks = checks + 1;
            if (late != 0) errors = errors + 1;
        end
        wait_idle(1000);
        check_eq32("test13: all 64 bytes popped, RXN fully drained, FIFO empty",
                   reg_stat_do & 32'h003F_0001, 32'h0);
        check_eq32("test13: ...RXN reads back 0", reg_rxn_do, 32'd0);

        /* ---- 14. seamless TXW in SPI mode 3, the display's mode ----
         * In mode 3 (CPOL=1, CPHA=1) the LAST edge of a byte is the sampling one,
         * and a seamless reload that loads the next byte's first bit on it moves
         * MOSI at the very edge the panel latches the byte's last bit on: the last
         * bit of every byte but the final one reads as the next byte's first --
         * the colour noise seen on the board. The next byte's first bit must wait
         * for the next shift edge. Two words, 8 bytes, as captured at the
         * sampling edges. */
        miso_hold = 1'b0;
        wait_idle(1000);
        cap3 = 64'b0; cap3_n = 0;
        ctrl_write(32'h0000_0003, 4'h1);           /* CPOL=1, CPHA=1, CS=0 */
        ctrl_write(32'h0000_0007, 4'h1);           /* ... CS=1 */
        txw_write(32'h4433_2211, wait_cycles);
        txw_write(32'h8877_6655, wait_cycles);
        wait_idle(2000);
        check_eqint("test14: 64 sampling edges in mode 3", cap3_n, 64);
        check_eq32("test14: the whole stream latches intact (high word)", cap3[63:32], 32'h1122_3344);
        check_eq32("test14: the whole stream latches intact (low word)",  cap3[31:0],  32'h5566_7788);
        ctrl_write(32'h0000_0000, 4'h1);           /* CS=0, mode 0 */

        check_eqint("hold: MOSI never changes on a sampling edge (any test, any mode)", hold_viol, 0);

        $display("[%8t ns] burst-path tests done", $time);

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
