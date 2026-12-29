/* Randomised stress for the RX burst path of rtl/spi/spi_master.v: the SD block
 * read as the driver does it (RXN=512, then 128 RXW pops) with a consumer that
 * pauses at random, at several clock dividers.
 *
 * Why a separate bench. sim/spi/tb_spi_master.v checks each burst feature exactly,
 * but at DIV=0 and with a consumer that is either ideal or paused once on
 * purpose. Two real bugs lived in what that leaves out: the engine's reload at
 * the end of a byte is gated by the SCK tick, which is every cycle at DIV=0
 * and so hides an ungated condition (a TX FIFO counter that drained div times
 * too fast; found at DIV=8), and an engine that does not stop when the RX FIFO
 * is full, which only shows when the consumer falls more than 32 bytes behind
 * (the CPU does, on a flash cache miss) and then hangs the consumer on bytes
 * that were dropped. Here the slave sends an incrementing byte stream, byte k
 * being k & 255, so every popped word is checked for its exact value, not just
 * counted -- a dropped byte shifts everything after it.
 *
 * Per divider: the consumer waits a random time before each RXW -- none,
 * short, up to ~700 clocks, or 1500-4000 (several times the 32 bytes x 16
 * clocks x (DIV+1) the FIFO can absorb) -- pops 128 words, then the engine
 * must be idle with the FIFO empty and RXN at 0. Verified to fail without the
 * engine's backpressure (words skip ahead, bytes lost).
 */

`timescale 1ns / 1ps

module tb_spi_stress;

    reg clk    = 1'b0;
    reg resetn = 1'b0;
    always #5 clk = ~clk;

    reg  [3:0]  reg_div_we = 4'b0, reg_rxn_we = 4'b0;
    reg  [31:0] reg_div_di = 32'b0, reg_rxn_di = 32'b0;
    reg         reg_rxw_re = 1'b0;
    wire        spi_miso;
    wire [31:0] reg_stat_do, reg_rxn_do, reg_rxw_do;
    wire        reg_rxw_wait;
    wire        spi_sck, spi_mosi, spi_cs_n;

    spi_master dut (
        .clk(clk), .resetn(resetn),
        .reg_div_we(reg_div_we), .reg_div_di(reg_div_di), .reg_div_do(),
        .reg_ctrl_we(4'b0), .reg_ctrl_di(32'b0), .reg_ctrl_do(),
        .reg_data_we(1'b0), .reg_data_re(1'b0), .reg_data_di(32'b0),
        .reg_data_do(), .reg_data_wait(),
        .reg_stat_do(reg_stat_do),
        .reg_txw_we(4'b0), .reg_txw_di(32'b0), .reg_txw_do(), .reg_txw_wait(),
        .reg_rxn_we(reg_rxn_we), .reg_rxn_di(reg_rxn_di), .reg_rxn_do(reg_rxn_do),
        .reg_rxw_re(reg_rxw_re), .reg_rxw_do(reg_rxw_do), .reg_rxw_wait(reg_rxw_wait),
        .spi_sck(spi_sck), .spi_mosi(spi_mosi), .spi_miso(spi_miso), .spi_cs_n(spi_cs_n)
    );

    /* slave: byte index advances at each FIFO-sourced byte's last edge; MISO
     * shifts that byte out MSB-first on the engine's own sample positions
     * (SPI mode 0, edge_cnt[3:1] = bit within the byte) */
    reg  [15:0] idx = 16'd0;
    wire [7:0]  cur = idx[7:0];
    wire [2:0]  bit_sel = 3'd7 - dut.edge_cnt[3:1];
    assign spi_miso = cur[bit_sel];
    always @(posedge clk)
        if (dut.state == 2'd1 && dut.tick && dut.cur_fifo && dut.edge_cnt == 4'd15)
            idx <= idx + 16'd1;

    integer divs [0:4];
    integer div_i, k, errs, total_errs, stall, wcyc, seed, maxstall, r;
    reg [7:0]  b0, b1, b2, b3;
    reg [31:0] want, got;

    initial begin
        divs[0] = 0; divs[1] = 1; divs[2] = 2; divs[3] = 3; divs[4] = 8;
        seed = 12345;
        total_errs = 0;
        repeat (3) @(posedge clk);
        @(negedge clk);
        resetn = 1'b1;

        for (div_i = 0; div_i < 5; div_i = div_i + 1) begin
            errs = 0;
            maxstall = 0;
            @(negedge clk); reg_div_di = divs[div_i]; reg_div_we = 4'hF;
            @(posedge clk); @(negedge clk); reg_div_we = 4'b0;
            idx = 16'd0;
            @(negedge clk); reg_rxn_di = 32'd512; reg_rxn_we = 4'hF;
            @(posedge clk); @(negedge clk); reg_rxn_we = 4'b0;

            for (k = 0; k < 128; k = k + 1) begin
                r = $random(seed);
                case (r & 3)
                    0: stall = 0;
                    1: stall = ((r >> 2) & 32'h7FFF) % 40;
                    2: stall = ((r >> 2) & 32'h7FFF) % 700;
                    3: stall = 1500 + (((r >> 2) & 32'h7FFF) % 2500);
                endcase
                if (stall > maxstall) maxstall = stall;
                repeat (stall) @(posedge clk);

                @(negedge clk); reg_rxw_re = 1'b1;
                @(posedge clk); #1;
                wcyc = 0;
                while (reg_rxw_wait && wcyc < 200000) begin
                    wcyc = wcyc + 1;
                    @(posedge clk); #1;
                end
                got = reg_rxw_wait ? 32'hDEAD_DEAD : reg_rxw_do;
                @(negedge clk); reg_rxw_re = 1'b0;

                b0 = k * 4; b1 = k * 4 + 1; b2 = k * 4 + 2; b3 = k * 4 + 3;
                want = {b3, b2, b1, b0};
                if (got !== want) begin
                    errs = errs + 1;
                    if (errs <= 3)
                        $display("  FAIL: div=%0d word %0d: got %08x want %08x (waited %0d)",
                                 divs[div_i], k, got, want, wcyc);
                end
            end

            repeat (200) @(posedge clk);
            if (dut.rx_used != 0 || dut.rxn_cnt != 0 || dut.state != 0) begin
                errs = errs + 1;
                $display("  FAIL: div=%0d end state: used=%0d rxn=%0d state=%0d",
                         divs[div_i], dut.rx_used, dut.rxn_cnt, dut.state);
            end
            $display("  div=%0d: %0s (longest consumer stall %0d clocks)",
                     divs[div_i], errs ? "FAIL" : "ok", maxstall);
            total_errs = total_errs + errs;
        end

        $display("");
        $display("================ summary ================");
        $display("  dividers run : 5, 128 words each");
        $display("  errors       : %0d", total_errs);
        if (total_errs == 0) $display("  RESULT: PASS");
        else                 $display("  RESULT: FAIL (%0d error(s))", total_errs);
        $display("=========================================");
        $finish;
    end

    initial begin
        #5_000_000_000;
        $display("  FAIL: timeout");
        $display("  RESULT: FAIL (timeout)");
        $finish;
    end

endmodule
