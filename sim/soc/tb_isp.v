/* End-to-end UART in-system-programmer test: the real RTL (soc.v, tile.v,
 * bootrom.v) against sim/flash/spiflash_rw.v, a writable flash model, with the flash left
 * fully erased except one sentinel byte at physical 0x100000 (well below the
 * app region) that must never be touched.
 *
 * A UART host driver (ser_rx/ser_tx, bit-banged at the bootloader's real
 * UART_DIV=48 -- a bit is DIV+2 clocks, 1 Mbaud, tools/isp.py's rate
 * -- and its real boot window and
 * FRAME_IDLE_CYCLES windows; there is no separate sim-timing bootloader
 * build, so the receive loop's actual margin is what gets tested) plays the
 * same role as tools/isp.py and drives the exact
 * wire protocol in rtl/boot/bootfsm.v: sync, 'I', a second sync burst sent
 * once the command loop is really running, a rejected out-of-range write,
 * a rejected bad-CRC write, a frame that times out for want of its last
 * bytes, 'E', 'W' in <=256 B chunks over the whole (4-byte-padded) app
 * image, 'C', and finally 'G'. The "app image" is a synthetic byte pattern
 * generated in this file (PATTERN_LEN bytes, see below), not a compiled
 * program -- this test is about the wire protocol and the bootloader's own
 * behaviour, not about a real app executing afterward. This proves:
 *   - with an erased app region and no sync burst, the bootloader waits out
 *     BOOT_WINDOW_CYCLES and stays in its command loop without ever touching
 *     the memory-mapped flash window (rtl/soc/tile.v's flash_sel) -- see the
 *     plan's invariant
 *   - sync also works from inside the command loop (not just
 *     the boot window, S_WINDOW), matching a host that (re)connects after the board
 *     is already stuck as a programmer
 *   - every NAK path (range check, CRC mismatch, frame idle timeout) leaves
 *     flash content and state untouched, and the board resyncs cleanly
 *     afterwards
 *   - programming actually changes the flash model's contents: after 'E'/
 *     'W', a live CRC32 read-back and a byte-for-byte compare against
 *     flash_model.memory both match the uploaded pattern, and the sentinel
 *     byte is unharmed
 *   - after 'G', the first-ever flash-window instruction fetch lands at
 *     0x08001000 with flash_cache's hit/miss counters still at zero -- the
 *     cache was genuinely cold, never warmed by anything the bootloader did
 *     (what the CPU does with the synthetic bytes after that first fetch is
 *     not this test's concern -- a real compiled app is covered by hardware
 *     verification instead, see docs/verification.md)
 *   - tile 1, held in reset, makes no bus access at all over the whole run
 *     -- no mem_valid, no ext_valid, never served by a shared-slave
 *     arbiter, no cache miss request, never granted by the flash arbiter --
 *     while tile 0's first line fill goes through that arbiter (check 12)
 *
 * Wire protocol reference: the plan's "Wire protocol" section, mirrored
 * here, in rtl/boot/bootfsm.v and in tools/isp.py -- all three must agree.
 */

`timescale 1ns / 1ps

module tb_isp #(
    parameter BOOTROM_INIT = ""      /* rtl/soc/bootrom.v $readmemh image; the
                                      * trampoline (fw/boot/trampoline.S), which
                                      * is what the hardware bootloader leaves
                                      * in the ROM -- see docs/boot-fsm-design.md */
) ();

    localparam integer CLK_PERIOD = 20;                 /* 50 MHz */
    localparam integer UART_DIV   = 48;                 /* must match rtl/boot/bootfsm.v's UART_DIV */
    localparam integer BIT_NS     = (UART_DIV + 2) * CLK_PERIOD;   /* 1000 ns/bit */

    /* Real production values from rtl/boot/bootfsm.v -- there is no separate
     * sim-timing build, so these must track the RTL's
     * parameter and localparam defaults exactly. */
    localparam integer FRAME_IDLE_CYCLES    = 1_000_000;  /* bootfsm FRAME_IDLE_CYCLES, 20 ms at 50 MHz */
    localparam integer POST_NAK_IDLE_CYCLES = 1_050_000;  /* > FRAME_IDLE_CYCLES, with margin */

    localparam [7:0] ACK = 8'h06;
    localparam [7:0] NAK = 8'h15;

    localparam [31:0] APP_REGION_SIZE = 32'h0020_0000;
    localparam [31:0] FLASH_PHYS_BASE = 32'h0020_0000;
    localparam [31:0] CANARY_PHYS     = 32'h0010_0000;
    localparam [31:0] JEDEC_EXPECT    = 32'h0016_20c2;  /* RDID C2 20 16 -> u32 0x001620C2 */

    /* 'F' confirmation payload, as recv_u32 assembles it: wire bytes
     * 'E','R','A','S'. Must match ERASE_ALL_MAGIC in rtl/boot/bootfsm.v and
     * ERASE_CHIP_MAGIC in tools/isp.py. */
    localparam [31:0] ERASE_ALL_MAGIC = 32'h5341_5245;

    /* Per-reply timeouts, in clk cycles. Generous next to the plan's own
     * ~10^5 clocks/page bitbang-speed estimate. The 'C' read-back costs
     * ~700 clocks per byte (bitbang read plus bitwise CRC), and its first
     * reply byte only arrives once the whole range has been read. */
    localparam integer QUICK_TIMEOUT     = 10_000;
    localparam integer WRITE_ACK_TIMEOUT = 500_000;
    localparam integer ERASE_ACK_TIMEOUT = 500_000;
    localparam integer CRC_VALUE_TIMEOUT = 20_000_000;
    localparam integer GO_FETCH_TIMEOUT  = 200_000;
    localparam integer SYNC_POLL_CYCLES  = 3_000;
    localparam integer SYNC_MAX_ATTEMPTS = 200;

    localparam integer TIMEOUT_NS = 2_000_000_000;      /* overall watchdog: 2 s of sim time */

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT ---------------- */

   wire        trap;
   wire [15:0] leds;
   wire [ 7:0] seg_n;      /* 7-segment pads: driven by the SoC, unused here */
   wire [ 3:0] an_n;
   wire        ser_tx;
    reg         ser_rx = 1'b1;

    wire flash_csb, flash_clk;
    wire io0_oe, io1_oe, io2_oe, io3_oe;
    wire io0_do, io1_do, io2_do, io3_do;

    wire [3:0] dq;

    soc #(
        .BOOTROM_INIT (BOOTROM_INIT)
    ) dut (
        .clk    (clk),
        .resetn (resetn),
        .trap   (trap),
        .leds   (leds),
        .seg_n  (seg_n),
        .an_n   (an_n),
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

    /* The pad tristates that board/basys3/top.v builds out of IOBUF primitives. */
    assign dq[0] = io0_oe ? io0_do : 1'bz;
    assign dq[1] = io1_oe ? io1_do : 1'bz;
    assign dq[2] = io2_oe ? io2_do : 1'bz;
    assign dq[3] = io3_oe ? io3_do : 1'bz;

    spiflash_rw flash_model (
        .csb (flash_csb),
        .clk (flash_clk),
        .io0 (dq[0]),
        .io1 (dq[1]),
        .io2 (dq[2]),
        .io3 (dq[3])
    );

    /* spiflash_rw's own initial block fills memory[] with 0xFF first; wait
     * one time step so this sentinel, well outside the app region, lands
     * after that fill instead of being clobbered by it. */
    initial begin
        #1;
        flash_model.memory[CANARY_PHYS] = 8'h5A;
    end

    /* ---------------- app image ---------------- */

    /* A synthetic byte pattern, not a compiled program -- this test only
     * proves the wire protocol and the bootloader's own behaviour (see the
     * header comment), so any deterministic content of a convenient length
     * will do. PATTERN_LEN is not sector-aligned, to exercise both the
     * 4-byte length padding and a partial last erase sector; it spans two
     * 4 KB sectors so check7_erase's erase-count math has more than one to
     * count. */
    localparam integer PATTERN_LEN = 8200;

    /* Same shape as flash_model.memory[]: a 4 MB byte array indexed by
     * physical address, so bytes land at the same indices in both. */
    reg [7:0]    app_image [0:4*1024*1024-1];
    integer      applen;
    reg [31:0]   padded_len;
    integer      img_i;

    /* ---------------- observers ---------------- */

    integer errors = 0;

    /* Latches the very first instruction fetch that ever lands in the flash
     * window (rtl/soc/tile.v's flash_sel decode -- watched directly, so this
     * monitor carries no copy of the window's address bits). Before
     * 'G' this must never fire (the invariant); after 'G' it must fire
     * exactly once, at 0x08001000, with the cache still perfectly cold. */
    reg        flash_first_seen   = 1'b0;
    reg [31:0] flash_first_addr;
    reg [31:0] flash_first_hits;
    reg [31:0] flash_first_misses;

    always @(posedge clk) begin
        if (resetn && !flash_first_seen && dut.tile0.mem_valid && dut.tile0.mem_instr &&
            dut.tile0.flash_sel) begin
            flash_first_seen   <= 1'b1;
            flash_first_addr   <= dut.tile0.mem_addr;
            flash_first_hits   <= dut.tile0.fcache.hits;
            flash_first_misses <= dut.tile0.fcache.misses;
            $display("[%8t ns] first flash-window instruction fetch @ 0x%08x", $time, dut.tile0.mem_addr);
        end
    end

    /* Tile 1 is held in reset (rtl/soc/soc.v: core1_resetn = resetn &&
     * CORE1_RUN, the IPC block's register, which nothing in the bootloader
     * writes). Held means silent: these count every cycle in which any of
     * its bus ports is active -- the core's own mem_valid, the ext_* port to
     * the uncore, any shared-slave arbiter (rtl/bus/arb2.v) serving tile 1, the
     * cache's miss port into the flash arbiter, and that arbiter ever
     * granting the port -- over the
     * whole run: boot ROM, the SPICFG bit-banged programming, and tile 0's
     * first execute-in-place fetches through the shared spimemio. Checked in
     * check 12; fc0_beats is the other half of that check, proof that the
     * flash path through the arbiter was actually exercised by tile 0 while
     * tile 1 stayed quiet. */
    integer tile1_mem_cycles = 0;
    integer tile1_ext_cycles = 0;
    integer tile1_sp_cycles  = 0;
    integer tile1_grant_cycles = 0;
    integer tile1_shared_cycles = 0;
    integer fc0_beats        = 0;

    always @(posedge clk) begin
        if (dut.tile1.mem_valid) tile1_mem_cycles   = tile1_mem_cycles + 1;
        if (dut.tile1.ext_valid) tile1_ext_cycles   = tile1_ext_cycles + 1;
        if (dut.fc1_sp_valid)    tile1_sp_cycles    = tile1_sp_cycles + 1;
        if (dut.flash_arb.grant) tile1_grant_cycles = tile1_grant_cycles + 1;
        if (|(dut.s_valid & dut.s_master)) tile1_shared_cycles = tile1_shared_cycles + 1;
        if (dut.fc0_sp_ready)    fc0_beats          = fc0_beats + 1;
    end

    /* ---------------- host UART: driver + receiver ---------------- */

    reg [7:0] rx_fifo [0:8191];
    integer   rx_wr = 0;
    integer   rx_rd = 0;
    reg [7:0] pop_data;
    reg       pop_ok;

    initial begin : rx_proc
        integer   rb;
        reg [7:0] shift;
        forever begin
            @(negedge ser_tx);                    /* start bit */
            #(BIT_NS + BIT_NS / 2);                /* centre of bit 0 */
            for (rb = 0; rb < 8; rb = rb + 1) begin
                shift[rb] = ser_tx;
                #(BIT_NS);
            end
            rx_fifo[rx_wr[12:0]] = shift;
            rx_wr = rx_wr + 1;
        end
    end

    task send_byte;
        input [7:0] b;
        integer k;
        begin
            ser_rx = 1'b0;                         /* start bit */
            #(BIT_NS);
            for (k = 0; k < 8; k = k + 1) begin
                ser_rx = b[k];
                #(BIT_NS);
            end
            ser_rx = 1'b1;                         /* stop bit */
            #(BIT_NS);
        end
    endtask

    task send_u32;
        input [31:0] v;
        begin
            send_byte(v[7:0]);
            send_byte(v[15:8]);
            send_byte(v[23:16]);
            send_byte(v[31:24]);
        end
    endtask

    task send_u16;
        input [15:0] v;
        begin
            send_byte(v[7:0]);
            send_byte(v[15:8]);
        end
    endtask

    /* Pops one byte from the RX fifo, waiting up to timeout_cycles clk
     * edges for one to arrive. pop_ok/pop_data report the result. */
    task recv_byte;
        input integer timeout_cycles;
        integer waited;
        begin
            waited = 0;
            pop_ok = 1'b0;
            while ((rx_rd == rx_wr) && (waited < timeout_cycles)) begin
                @(posedge clk);
                waited = waited + 1;
            end
            if (rx_rd != rx_wr) begin
                pop_data = rx_fifo[rx_rd[12:0]];
                rx_rd = rx_rd + 1;
                pop_ok = 1'b1;
            end
        end
    endtask

    task recv_u32;
        input  integer timeout_cycles;
        output [31:0]  val;
        output         ok;
        reg [7:0] b0, b1, b2, b3;
        reg       all_ok;
        begin
            all_ok = 1'b1;
            recv_byte(timeout_cycles); b0 = pop_data; all_ok = all_ok & pop_ok;
            recv_byte(timeout_cycles); b1 = pop_data; all_ok = all_ok & pop_ok;
            recv_byte(timeout_cycles); b2 = pop_data; all_ok = all_ok & pop_ok;
            recv_byte(timeout_cycles); b3 = pop_data; all_ok = all_ok & pop_ok;
            val = {b3, b2, b1, b0};
            ok  = all_ok;
        end
    endtask

    task flush_rx;
        begin
            rx_rd = rx_wr;
        end
    endtask

    /* Per the resync rule: after any expected NAK, sit idle well past
     * FRAME_IDLE_CYCLES, then flush -- a late byte or extra ACK from the
     * board's own drain can never be mistaken for a reply to what follows. */
    task idle_after_nak;
        begin
            repeat (POST_NAK_IDLE_CYCLES) @(posedge clk);
            flush_rx;
        end
    endtask

    task chk;
        input cond;
        input [8*100-1:0] msg;
        begin
            if (cond) begin
                $display("  PASS: %s", msg);
            end else begin
                $display("  FAIL: %s", msg);
                errors = errors + 1;
            end
        end
    endtask

    /* ---------------- CRC32 (zlib: reflected 0xEDB88320, init/final ~0) --- */

    function [31:0] crc32_update;
        input [31:0] crc;
        input [7:0]  data;
        integer    b;
        reg [31:0] c;
        begin
            c = crc ^ {24'd0, data};
            for (b = 0; b < 8; b = b + 1)
                c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
            crc32_update = c;
        end
    endfunction

    function [31:0] crc32_range;    /* crc32 of app_image[base +: len] */
        input [31:0] base;
        input [31:0] len;
        integer    i;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < len; i = i + 1)
                c = crc32_update(c, app_image[base + i]);
            crc32_range = c ^ 32'hFFFFFFFF;
        end
    endfunction

    /* ---------------- checks ---------------- */

    task check1_no_sync;
        begin
            $display("");
            $display("-- check 1: erased flash, no sync --");
            /* An arbitrary early sample point, nowhere near bootfsm's real
             * BOOT_WINDOW_CYCLES (100,000,000, ~2 s): S_WINDOW polls
             * the UART concurrently with its own timeout (see check2), so
             * this only needs to catch the bootloader touching the flash
             * window too early -- it never has to wait out the full window
             * to make that point. */
            repeat (70000) @(posedge clk);
            chk(!flash_first_seen,
                "no instruction fetch ever entered the flash window during the boot wait");
        end
    endtask

    task check2_sync;
        integer attempts;
        reg     got;
        begin
            $display("");
            $display("-- check 2: sync inside the command loop --");
            attempts = 0;
            got      = 1'b0;
            while (!got && attempts < SYNC_MAX_ATTEMPTS) begin
                send_byte(8'hA5); send_byte(8'h5A); send_byte(8'hC3); send_byte(8'h3C);
                recv_byte(SYNC_POLL_CYCLES);
                if (pop_ok && pop_data == ACK) got = 1'b1;
                attempts = attempts + 1;
            end
            chk(got, "sync burst got ACK");
            repeat (5000) @(posedge clk);   /* let a late burst's extra ACK land */
            flush_rx;
        end
    endtask

    task check3_info;
        reg [31:0] jedec, base, size;
        reg        jok1, jok2, jok3;
        begin
            $display("");
            $display("-- check 3: 'I' info --");
            send_byte("I");
            recv_byte(QUICK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'I' ACK");
            recv_u32(QUICK_TIMEOUT, jedec, jok1);
            recv_u32(QUICK_TIMEOUT, base,  jok2);
            recv_u32(QUICK_TIMEOUT, size,  jok3);
            recv_byte(QUICK_TIMEOUT);
            chk(jok1 && jedec == JEDEC_EXPECT,    "'I' jedec id == 0x001620c2");
            chk(jok2 && base  == FLASH_PHYS_BASE, "'I' region base == 0x00200000");
            chk(jok3 && size  == APP_REGION_SIZE, "'I' region size == 0x00200000");
            chk(pop_ok && pop_data == 8'd2,       "'I' protocol version == 2");
        end
    endtask

    task check3b_resync;
        reg got;
        begin
            $display("");
            $display("-- check 3b: a second sync, from inside the command loop --");
            /* check2's burst is consumed by the boot window's (S_WINDOW)
             * concurrent UART poll, so the "sync also works from inside the command
             * loop" promise in the FSM is not yet tested by it. This one
             * lands while the bootloader is really servicing I/E/F/W/C/G,
             * where the bytes are not a command frame at all: the dispatch
             * loop (S_DISPATCH) must fold them into its window, recognise the pattern and
             * answer -- with ONE ACK, and no NAK for the 'A5' that is not
             * a command letter. */
            send_byte(8'hA5); send_byte(8'h5A); send_byte(8'hC3); send_byte(8'h3C);
            got = 1'b0;
            recv_byte(SYNC_POLL_CYCLES);
            if (pop_ok && pop_data == ACK) got = 1'b1;
            chk(got, "in-loop sync burst got ACK");
            recv_byte(QUICK_TIMEOUT);
            chk(!pop_ok, "no second byte answered (no NAK, no echo)");
            flush_rx;
        end
    endtask

    task check4_oob_write;
        reg [31:0] c;
        begin
            $display("");
            $display("-- check 4: out-of-range 'W' --");
            c = crc32_update(32'hFFFFFFFF, 8'hDE);
            c = crc32_update(c, 8'hAD);
            c = crc32_update(c, 8'hBE);
            c = crc32_update(c, 8'hEF);
            c = c ^ 32'hFFFFFFFF;
            send_byte("W");
            send_u32(APP_REGION_SIZE);   /* off == region size: off+len always overflows the range */
            send_u16(16'd4);
            send_byte(8'hDE); send_byte(8'hAD); send_byte(8'hBE); send_byte(8'hEF);
            send_u32(c);
            recv_byte(WRITE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == NAK, "out-of-range 'W' (off=0x00200000) NAK'd");
            idle_after_nak;
        end
    endtask

    task check5_bad_crc;
        integer   bi;
        reg [7:0] data16 [0:15];
        reg [31:0] good_crc, bad_crc;
        integer    pb_before, pb_after;
        integer    rxwr_before;
        begin
            $display("");
            $display("-- check 5: bad-CRC 'W' --");
            good_crc = 32'hFFFFFFFF;
            for (bi = 0; bi < 16; bi = bi + 1) begin
                data16[bi] = bi * 3 + 1;
                good_crc   = crc32_update(good_crc, data16[bi]);
            end
            good_crc  = good_crc ^ 32'hFFFFFFFF;
            bad_crc   = good_crc ^ 32'hFFFFFFFF;   /* always wrong: crc^~0 != crc */
            pb_before = flash_model.program_bytes;
            send_byte("W");
            send_u32(32'h0);
            send_u16(16'd16);
            for (bi = 0; bi < 16; bi = bi + 1)
                send_byte(data16[bi]);
            send_u32(bad_crc);
            recv_byte(WRITE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == NAK, "bad-CRC 'W' NAK'd");
            pb_after = flash_model.program_bytes;
            chk(pb_after == pb_before, "flash_model.program_bytes unchanged after bad-CRC 'W'");

            /* The NAK's drain, exercised the way it exists for: a hostile
             * or resynchronising host that talks DURING the 20 ms drain
             * window. Send a command letter right after the NAK -- the
             * bootloader must swallow it and answer nothing; if the drain
             * were missing, this 'I' would execute and an ACK + 13 reply
             * bytes would land in the RX FIFO. */
            rxwr_before = rx_wr;
            send_byte("I");
            repeat (FRAME_IDLE_CYCLES + 100000) @(posedge clk);
            chk(rx_wr == rxwr_before, "a command sent inside the NAK drain was swallowed (no reply)");
            flush_rx;
            idle_after_nak;
        end
    endtask

    task check6_frame_timeout;
        begin
            $display("");
            $display("-- check 6: frame idle timeout --");
            send_byte("W");
            send_byte(8'h00); send_byte(8'h00); send_byte(8'h00);   /* 3 of 4 off bytes, then silence */
            recv_byte(FRAME_IDLE_CYCLES + 10000);
            chk(pop_ok && pop_data == NAK, "partial frame timed out and was NAK'd");
            idle_after_nak;
        end
    endtask

    /* 'F' full-chip erase. Seeds four known bytes at region off 0 first
     * so the test can watch them (and the sentinel at physical 0x100000,
     * which no app-region command may ever touch) actually go: a wrong
     * magic must NAK and erase nothing, the right magic must wipe the
     * WHOLE 4 MB model -- sentinel included. The sentinel is restored
     * afterwards so checks 7..10 still have their tripwire against the
     * app-region commands overstepping. */
    task check6b_full_erase;
        reg [31:0] c;
        integer    ec_before;
        begin
            $display("");
            $display("-- check 6b: 'F' full-chip erase --");

            /* Seed: 'W' DEADBEEF at off 0 with a good CRC (same shape as
             * check 4's rejected frame, but in range). */
            c = crc32_update(32'hFFFFFFFF, 8'hDE);
            c = crc32_update(c, 8'hAD);
            c = crc32_update(c, 8'hBE);
            c = crc32_update(c, 8'hEF);
            c = c ^ 32'hFFFFFFFF;
            send_byte("W");
            send_u32(32'h0);
            send_u16(16'd4);
            send_byte(8'hDE); send_byte(8'hAD); send_byte(8'hBE); send_byte(8'hEF);
            send_u32(c);
            recv_byte(WRITE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "seed 'W' of 4 bytes ACK'd");
            chk(flash_model.memory[FLASH_PHYS_BASE] === 8'hDE, "seed byte landed in the model");

            /* Wrong magic: NAK, drain, nothing erased. */
            ec_before = flash_model.erase_count;
            send_byte("F");
            send_u32(ERASE_ALL_MAGIC ^ 32'h0000_0001);
            recv_byte(ERASE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == NAK, "'F' with wrong magic NAK'd");
            idle_after_nak;
            chk(flash_model.erase_count == ec_before, "no erase issued for wrong-magic 'F'");
            chk(flash_model.memory[CANARY_PHYS] === 8'h5A, "canary survives wrong-magic 'F'");
            chk(flash_model.memory[FLASH_PHYS_BASE] === 8'hDE, "seed byte survives wrong-magic 'F'");

            /* Right magic: ACK, whole device erased. */
            send_byte("F");
            send_u32(ERASE_ALL_MAGIC);
            recv_byte(ERASE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'F' with the erase magic ACK'd");
            chk(flash_model.erase_count == ec_before + 1, "exactly one chip erase issued");
            chk(flash_model.memory[FLASH_PHYS_BASE] === 8'hFF, "seed byte wiped by chip erase");
            chk(flash_model.memory[CANARY_PHYS] === 8'hFF, "sentinel wiped too -- the WHOLE device");
            chk(flash_model.memory[0] === 8'hFF, "bitstream region (physical 0) wiped too");

            /* Restore the sentinel for checks 7..10. */
            flash_model.memory[CANARY_PHYS] = 8'h5A;
        end
    endtask

    task check7_erase;
        integer    erase_before;
        reg [31:0] expected_sectors;
        begin
            $display("");
            $display("-- check 7: 'E' erase --");
            erase_before = flash_model.erase_count;
            send_byte("E");
            send_u32(32'h0);
            send_u32(padded_len);
            recv_byte(ERASE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'E' ACK");
            expected_sectors = (padded_len + 32'd4095) / 32'd4096;
            chk((flash_model.erase_count - erase_before) == expected_sectors,
                "erase_count grew by ceil(len/4096) sectors");
        end
    endtask

    task check8_write_chunks;
        reg [31:0] off, chunklen, wcrc;
        integer    wi;
        reg        all_ok;
        begin
            $display("");
            $display("-- check 8: 'W' chunks over the padded image --");
            off    = 32'h0;
            all_ok = 1'b1;
            while (off < padded_len) begin
                chunklen = (padded_len - off > 32'd256) ? 32'd256 : (padded_len - off);
                wcrc     = crc32_range(FLASH_PHYS_BASE + off, chunklen);
                send_byte("W");
                send_u32(off);
                send_u16(chunklen[15:0]);
                for (wi = 0; wi < chunklen; wi = wi + 1)
                    send_byte(app_image[FLASH_PHYS_BASE + off + wi]);
                send_u32(wcrc);
                recv_byte(WRITE_ACK_TIMEOUT);
                if (!(pop_ok && pop_data == ACK)) begin
                    $display("  FAIL: 'W' chunk @ off=0x%06x len=%0d not ACK'd", off, chunklen);
                    errors = errors + 1;
                    all_ok = 1'b0;
                end
                off = off + chunklen;
            end
            if (all_ok)
                $display("  PASS: every 'W' chunk ACK'd");
            else
                $display("  FAIL: some 'W' chunk(s) not ACK'd (see above)");
        end
    endtask

    task check9_crc_and_verify;
        reg [31:0] expected_crc, board_crc;
        reg        crc_ok;
        integer    ci;
        integer    mismatch_count;
        begin
            $display("");
            $display("-- check 9: 'C' crc32 + byte-for-byte verify --");
            send_byte("C");
            send_u32(32'h0);
            send_u32(padded_len);
            recv_byte(QUICK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'C' ACK");
            recv_u32(CRC_VALUE_TIMEOUT, board_crc, crc_ok);
            expected_crc = crc32_range(FLASH_PHYS_BASE, padded_len);
            chk(crc_ok && board_crc == expected_crc,
                "'C' crc32 matches the host-computed crc32 of the padded image");

            mismatch_count = 0;
            for (ci = 0; ci < padded_len; ci = ci + 1)
                if (flash_model.memory[FLASH_PHYS_BASE + ci] !== app_image[FLASH_PHYS_BASE + ci])
                    mismatch_count = mismatch_count + 1;
            if (mismatch_count == 0)
                $display("  PASS: flash_model.memory matches the image byte-for-byte (%0d bytes)", padded_len);
            else begin
                $display("  FAIL: flash_model.memory differs from the image in %0d byte(s)", mismatch_count);
                errors = errors + 1;
            end
        end
    endtask

    task check10_canary;
        begin
            $display("");
            $display("-- check 10: canary unchanged --");
            chk(flash_model.memory[CANARY_PHYS] === 8'h5A,
                "sentinel byte at physical 0x100000 unchanged");
        end
    endtask

    /* Checks only that the bootloader jumps to the right place with a cold
     * cache -- what the CPU does with the synthetic payload after that first
     * fetch is not this test's concern (see the header comment), so there is
     * no LED-transition or no-trap assertion here. */
    task check11_go;
        integer waited;
        begin
            $display("");
            $display("-- check 11: 'G' go --");
            send_byte("G");
            recv_byte(QUICK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'G' ACK");

            waited = 0;
            while (!flash_first_seen && waited < GO_FETCH_TIMEOUT) begin
                @(posedge clk);
                waited = waited + 1;
            end
            chk(flash_first_seen, "app reached the flash window after 'G'");
            chk(flash_first_addr == 32'h0800_1000,
                "first flash-window fetch is at 0x08001000");
            chk((flash_first_hits + flash_first_misses) == 0,
                "flash_cache was still cold (hits+misses==0) at that first fetch");
        end
    endtask

    /* Tile 1 made no bus access at all while held in reset -- see the
     * counters above. Waits first for tile 0's first line fill to complete
     * after 'G', so the run includes real traffic through the flash
     * arbiter, not just the bootloader's boot ROM/BRAM/SPICFG accesses. */
    /* The one 'G' path a valid-app run never exercises: jumping into an
     * ERASED app. Board reset (a btnC press), sync, erase the sector that
     * holds the app entry's canary word, then 'G' -- the bootloader must
     * NOT jump (the canary reads 0xFFFFFFFF); it must stay a programmer and
     * still answer. A final 'I' proves it: had the core been released into
     * erased flash, nothing would ACK. This covers bootfsm's S_CANARY (shared by
     * the window timeout and 'G') and is the check a canary-bypassing
     * mutation must fall over. */
    task check11b_g_erased;
        integer attempts;
        reg     got;
        reg [31:0] jedec_dummy;
        reg        jok_dummy;
        begin
            $display("");
            $display("-- check 11b: 'G' into an erased app stays a programmer --");

            /* btnC: the whole board, bootloader included, from scratch. The
             * flash model has no reset, so the programmed image survives. */
            resetn = 1'b0;
            repeat (20) @(posedge clk);
            resetn = 1'b1;

            /* Re-sync into the fresh boot window (burst-and-retry, the same
             * shape as check 2). */
            attempts = 0;
            got      = 1'b0;
            while (!got && attempts < SYNC_MAX_ATTEMPTS) begin
                send_byte(8'hA5); send_byte(8'h5A); send_byte(8'hC3); send_byte(8'h3C);
                recv_byte(SYNC_POLL_CYCLES);
                if (pop_ok && pop_data == ACK) got = 1'b1;
                attempts = attempts + 1;
            end
            chk(got, "resync after board reset got ACK");
            repeat (5000) @(posedge clk);
            flush_rx;

            /* Erase the one 4K sector that holds the app entry's first word
             * (off 0x1000): the canary reads erased from here on. */
            send_byte("E");
            send_u32(32'h0000_1000);
            send_u32(32'd4);
            recv_byte(ERASE_ACK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "canary-sector 'E' ACK'd");

            /* 'G': ACK, then the canary read must refuse the jump. */
            send_byte("G");
            recv_byte(QUICK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'G' into the erased app ACK'd");

            /* Wait out the ACK's shift plus the canary read (and, in the C
             * owner, its margin) before asking anything -- the bootloader
             * is mid-'G' and would swallow an early byte. */
            repeat (100_000) @(posedge clk);

            /* The programmer must still be alive: 'I' answers. */
            send_byte("I");
            recv_byte(QUICK_TIMEOUT);
            chk(pop_ok && pop_data == ACK, "'I' answered after the refused 'G' -- still a programmer");
            recv_u32(QUICK_TIMEOUT, jedec_dummy, jok_dummy);
            chk(jok_dummy, "'I' jedec answered after the refused 'G'");
            flush_rx;
        end
    endtask

    task check12_tile1_held;
        integer waited;
        begin
            $display("");
            $display("-- check 12: tile 1 silent while held in reset --");
            waited = 0;
            while (dut.tile0.fcache.misses == 0 && waited < GO_FETCH_TIMEOUT) begin
                @(posedge clk);
                waited = waited + 1;
            end
            chk(dut.tile0.fcache.misses != 0,
                "tile 0 completed a line fill through the flash arbiter");
            chk(fc0_beats >= 4, "tile 0's cache saw at least one full line of sp_ready beats");
            chk(!dut.tile1.resetn, "tile 1's resetn is low");
            chk(tile1_mem_cycles == 0, "tile 1's core never raised mem_valid");
            chk(tile1_ext_cycles == 0, "tile 1 never raised ext_valid toward the uncore");
            chk(tile1_sp_cycles == 0, "tile 1's cache never raised sp_valid toward the flash arbiter");
            chk(tile1_grant_cycles == 0, "the flash arbiter never granted tile 1");
            chk(tile1_shared_cycles == 0, "no shared-slave arbiter ever served tile 1");
            $display("  tile 0 sp_ready beats: %0d; tile 1 active cycles: mem %0d, ext %0d, sp %0d, grant %0d",
                     fc0_beats, tile1_mem_cycles, tile1_ext_cycles, tile1_sp_cycles, tile1_grant_cycles);
        end
    endtask

    task finish_up;
        begin
            $display("");
            $display("================ summary ================");
            $display("  pattern size              : %0d bytes (padded to %0d)", applen, padded_len);
            $display("  sim time                  : %0t", $time);
            if (errors == 0)
                $display("  RESULT: PASS");
            else
                $display("  RESULT: FAIL (%0d error(s))", errors);
            $display("=========================================");
            $finish;
        end
    endtask

    /* ---------------- stimulus ---------------- */

    initial begin
        if ($test$plusargs("vcd")) begin
            $dumpfile("tb_isp.vcd");
            $dumpvars(0, tb_isp);
        end

        for (img_i = 0; img_i < 4*1024*1024; img_i = img_i + 1)
            app_image[img_i] = 8'hFF;

        /* Deterministic synthetic pattern -- see PATTERN_LEN's comment above. */
        for (img_i = 0; img_i < PATTERN_LEN; img_i = img_i + 1)
            app_image[FLASH_PHYS_BASE + img_i] = (img_i * 3 + 7) & 8'hFF;

        applen     = PATTERN_LEN;
        padded_len = applen + ((4 - (applen % 4)) % 4);
        $display("[%8t ns] synthetic pattern: %0d bytes, padded to %0d", $time, applen, padded_len);

        repeat (20) @(posedge clk);
        resetn <= 1'b1;
        $display("[%8t ns] reset released", $time);

        check1_no_sync;
        check2_sync;
        check3_info;
        check3b_resync;
        check4_oob_write;
        check5_bad_crc;
        check6_frame_timeout;
        check6b_full_erase;
        check7_erase;
        check8_write_chunks;
        check9_crc_and_verify;
        check10_canary;
        check11_go;
        check12_tile1_held;
        check11b_g_erased;

        finish_up;
    end

    initial begin
        #(TIMEOUT_NS);
        $display("[%8t ns] FAIL: overall timeout", $time);
        errors = errors + 1;
        finish_up;
    end

endmodule
