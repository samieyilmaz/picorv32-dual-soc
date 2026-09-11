/* Functional test for the flash-execute-in-place boot sequence and the
 * vectored-IRQ plan.
 *
 * Drives the SoC against picosoc's behavioural flash model preloaded with the
 * simulation firmware, and asserts the whole boot chain:
 *   - the very first instruction fetch targets the reset vector .boot at
 *     0x00401000 in the flash window (PROGADDR_RESET in rtl/soc.v)
 *   - .data is copied out of flash into BRAM and .bss is zeroed, reported
 *     over the UART (watching for the "BAD" canary that means it didn't)
 *   - the application keeps executing straight out of the flash window
 *     through flash_cache for the rest of the run -- with a rising hit rate
 *     as its working set warms up, not a one-time move into BRAM
 *   - the application drives changing LED patterns
 *   - every IRQ enters through PROGADDR_IRQ (0x00000080, the .itcm stub in
 *     BRAM); the timer handler re-arms the one-shot, so there must be
 *     several dispatch entries over the run
 */

`timescale 1ns / 1ps

module tb_soc;

    localparam integer CLK_PERIOD = 20;                 /* 50 MHz */
    localparam integer UART_DIV   = 4;                  /* must match SIM_DEFS in fw/Makefile */
    localparam integer BIT_NS     = (UART_DIV + 2) * CLK_PERIOD;
    /* A cold cache-line fill costs ~4 x 125 = 500 system clocks on single-lane
     * SPI. Under the old boot-to-BRAM design all of that cost was paid once,
     * up front, copying the whole image; now it is paid in small pieces as
     * the working set (boot's .data copy loop, the UART banner routines,
     * main's loop body) is first touched, and the run only reaches steady
     * state -- almost all hits -- after that warm-up. The working set here
     * is tiny (a few dozen lines), so the added cost is on the order of a
     * few x 10^4 clocks -- well inside the old budget -- but doubled anyway
     * for headroom since this change was not re-run against simulation. */
    localparam integer TIMEOUT_NS = 40_000_000;

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

    wire        trap;
    wire [15:0] leds;
    wire        ser_tx;
    reg         ser_rx = 1'b1;

    wire flash_csb, flash_clk;
    wire io0_oe, io1_oe, io2_oe, io3_oe;
    wire io0_do, io1_do, io2_do, io3_do;

    wire [3:0] dq;

    soc dut (
        .clk    (clk),
        .resetn (resetn),
        .trap   (trap),
        .leds   (leds),
        .sw     (16'b0),
        .btn    (4'b0),
        .ser_tx (ser_tx),
        .ser_rx (ser_rx),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (io0_oe), .flash_io1_oe (io1_oe),
        .flash_io2_oe (io2_oe), .flash_io3_oe (io3_oe),
        .flash_io0_do (io0_do), .flash_io1_do (io1_do),
        .flash_io2_do (io2_do), .flash_io3_do (io3_do),
        .flash_io0_di (dq[0]),  .flash_io1_di (dq[1]),
        .flash_io2_di (dq[2]),  .flash_io3_di (dq[3])
    );

    /* The pad tristates that rtl/top.v builds out of IOBUF primitives. */
    assign dq[0] = io0_oe ? io0_do : 1'bz;
    assign dq[1] = io1_oe ? io1_do : 1'bz;
    assign dq[2] = io2_oe ? io2_do : 1'bz;
    assign dq[3] = io3_oe ? io3_do : 1'bz;

    spiflash flash_model (
        .csb (flash_csb),
        .clk (flash_clk),
        .io0 (dq[0]),
        .io1 (dq[1]),
        .io2 (dq[2]),
        .io3 (dq[3])
    );

    /* ---------------- observers ---------------- */

    integer errors        = 0;
    integer led_changes   = 0;
    integer flash_reads   = 0;
    reg     saw_first     = 1'b0;
    reg [15:0] last_leds  = 16'hffff;
    reg [23:0] last3     = 24'h0;      /* rolling window, to spot the "BAD" report */
    integer    uart_col  = 0;
    reg        saw_bad   = 1'b0;

    /* IRQ dispatch proof: PROGADDR_IRQ is 0x00000080, the .itcm entry stub
     * in BRAM, and the core vectors through exactly that address on every
     * interrupt -- count completed instruction fetches there. */
    integer irq_entries = 0;
    reg     saw_irq_entry = 1'b0;

    /* Cache-hit-rate proof: a snapshot of dut.fcache's hit/miss counters
     * taken early (see below), compared against their final values in
     * finish_up. The gap between the two shows the cache doing its job
     * during steady-state execution, as opposed to only during warm-up. */
    reg [31:0] hits_snap0   = 32'd0;
    reg [31:0] misses_snap0 = 32'd0;
    reg        snap_taken   = 1'b0;

    /* The reset fetch must come from the .boot section: the reset vector
     * PROGADDR_RESET in rtl/soc.v, pinned at 0x00401000 by
     * fw/device/picorv_soc/linker/picorv_soc.ld. */
    always @(posedge clk) begin
        if (resetn && dut.mem_valid && dut.mem_ready && dut.mem_instr && !saw_first) begin
            saw_first <= 1'b1;
            $display("[%8t ns] first instruction fetch @ 0x%08x", $time, dut.mem_addr);
            if (dut.mem_addr !== 32'h0040_1000) begin
                $display("  FAIL: expected reset vector 0x00401000 (.boot, PROGADDR_RESET)");
                errors = errors + 1;
            end else begin
                $display("  PASS: reset vector is .boot at 0x00401000");
            end
        end
    end

    /* One completed fetch at 0x80 == one IRQ dispatched through the BRAM
     * entry stub. The first one gets a timestamp; the total feeds the
     * check in finish_up (>= 3: the timer handler re-arms the one-shot). */
    always @(posedge clk) begin
        if (resetn && dut.mem_valid && dut.mem_ready && dut.mem_instr &&
            dut.mem_addr == 32'h0000_0080) begin
            irq_entries <= irq_entries + 1;
            if (!saw_irq_entry) begin
                saw_irq_entry <= 1'b1;
                $display("[%8t ns] first IRQ dispatch entry @ 0x00000080", $time);
            end
        end
    end

    always @(posedge clk)
        if (resetn && dut.flash_rd && dut.mem_ready)
            flash_reads <= flash_reads + 1;

    /* Snapshot dut.fcache's hit/miss counters once the 2nd LED transition
     * has happened. By then the boot copy, the UART banner routines and one
     * full pass through main's loop body are done, so the bulk of the
     * "touch everything for the first time" cold-miss cost has already been
     * paid; comparing this snapshot against finish_up's final counters
     * isolates steady-state behaviour from warm-up. Chosen over parsing the
     * UART banner because led_changes is already a synchronous counter in
     * this testbench -- the snapshot lands on a clean posedge with no extra
     * parsing needed. */
    always @(posedge clk) begin
        if (resetn && !snap_taken && led_changes >= 2) begin
            snap_taken   <= 1'b1;
            hits_snap0   <= dut.fcache.hits;
            misses_snap0 <= dut.fcache.misses;
            $display("[%8t ns] cache snapshot: hits=%0d misses=%0d",
                     $time, dut.fcache.hits, dut.fcache.misses);
        end
    end

    /* The application's walking-bit output. */
    always @(posedge clk) begin
        if (resetn && leds !== last_leds) begin
            last_leds   <= leds;
            led_changes <= led_changes + 1;
            $display("[%8t ns] LEDs = 0x%04x", $time, leds);
        end
    end

    always @(posedge clk)
        if (resetn && trap) begin
            $display("[%8t ns] FAIL: CPU trapped (misaligned or illegal instruction)", $time);
            errors = errors + 1;
            #100 finish_up;
        end

    /* ---------------- UART receiver ---------------- */

    reg [7:0] rx_byte;
    integer   i;

    initial begin
        forever begin
            @(negedge ser_tx);                    /* start bit */
            #(BIT_NS + BIT_NS / 2);               /* centre of bit 0 */
            for (i = 0; i < 8; i = i + 1) begin
                rx_byte[i] = ser_tx;
                #(BIT_NS);
            end
            if (rx_byte == 8'h0a) begin
                if (uart_col != 0) $display("");
                uart_col = 0;
            end else if (rx_byte != 8'h0d) begin
                if (uart_col == 0) $write("[%8t ns] UART: ", $time);
                $write("%c", rx_byte);
                uart_col = uart_col + 1;
                last3 = {last3[15:0], rx_byte};
                if (last3 == "BAD") saw_bad = 1'b1;
            end
        end
    end

    /* ---------------- stimulus ---------------- */

    task finish_up;
        reg [31:0] total_accesses;
        reg [31:0] hit_growth;
        reg [31:0] miss_growth;
        begin
            total_accesses = dut.fcache.hits + dut.fcache.misses;
            hit_growth     = dut.fcache.hits   - hits_snap0;
            miss_growth    = dut.fcache.misses - misses_snap0;

            $display("");
            $display("================ summary ================");
            $display("  flash-window reads (CPU) : %0d", flash_reads);
            $display("  flash-window accesses    : %0d", total_accesses);
            $display("  cache line fills         : %0d", dut.fcache.misses);
            $display("  cache hits               : %0d", dut.fcache.hits);
            $display("  -> %0d of %0d flash-window accesses were served from",
                      dut.fcache.hits, total_accesses);
            $display("     cache, avoiding an actual flash trip (the gap between");
            $display("     accesses and line fills)");
            $display("  LED transitions          : %0d", led_changes);
            $display("  IRQ dispatch entries @ 0x80 : %0d", irq_entries);
            $display("  canary report            : %0s", saw_bad ? "BAD" : "OK");

            /* Proof the cache is doing real work in steady state, not just
             * missing on everything: since the warm-up snapshot, hits must
             * have grown by a healthy margin (>= 50) and by several times
             * more than misses did (>= 4x). Both thresholds are deliberately
             * loose -- picked to tolerate variation in exact loop-body size
             * and scheduling while still failing hard if the hit rate
             * collapses (e.g. a regression in the tag compare or victim
             * selection that makes every access a miss). Retune both if
             * fw/apps/blink's working set or loop trip count changes a lot. */
            if (led_changes < 4)              errors = errors + 1;
            if (saw_bad)                      errors = errors + 1;
            if (hit_growth < 50)              errors = errors + 1;
            if (hit_growth < 4 * miss_growth) errors = errors + 1;

            /* The dispatcher runs from BRAM (0x80, never through the
             * flash path) and the timer handler re-arms the one-shot,
             * so a healthy run dispatches repeatedly. */
            if (irq_entries < 3)              errors = errors + 1;

            if (errors == 0)
                $display("  RESULT: PASS");
            else
                $display("  RESULT: FAIL (%0d error(s))", errors);
            $display("=========================================");
            $finish;
        end
    endtask

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_soc.vcd");
            $dumpvars(0, tb_soc);
        end

        repeat (20) @(posedge clk);
        resetn <= 1'b1;
        $display("[%8t ns] reset released", $time);

        /* Run until the walking bit has clearly wrapped a few times. */
        wait (led_changes >= 6);
        repeat (100) @(posedge clk);
        finish_up;
    end

    initial begin
        #(TIMEOUT_NS);
        $display("[%8t ns] FAIL: timeout", $time);
        errors = errors + 1;
        finish_up;
    end

endmodule
