/* Two-core test on the real SoC: rtl/soc.v with both tiles, the dual-ported
 * boot ROM (the real bootloader.hex, so core 1's real stub), the mailbox RAM,
 * the IPC block, the shared-slave arbiters and sim/spiflash_rw.v as the flash,
 * running the real firmware images of fw/examples/dualcore/ (a normal
 * `make firmware` output). Built once under Verilator and run twice, once per
 * image, selected by plusargs (see sim/sim.mk's simdual):
 *
 *   +MODE=0  dualcore:      core 0 starts core 1, which writes a pattern into a
 *                           .shared_bss word and sends a FIFO word; core 0
 *                           checks both and the start-up rules (see main.c).
 *   +MODE=1  dualcore_stop: core 1 writes SPI data bytes back to back, core 0
 *                           stops it in the middle of one and sends a byte of
 *                           its own to the same SPI block (see stop_test.c).
 *   +MODE=2  dualcore_own:  peripheral ownership, switch/button interrupt
 *                           routing and the GPIO aliases (see own_test.c).
 *   +MODE=3  dualcore_sync: the upper API layer -- both cores increment one
 *                           mutex-protected shared counter 10000 times each
 *                           (exactly 20000, the check a broken mutex fails),
 *                           plus semaphore/queue fed from core 1's timer IRQ,
 *                           the message pool and the log ring (see
 *                           sync_test.c).
 *   +MODE=4  dualslide_synth: the two-core slideshow with a synthetic frame
 *                           stream (fw/examples/dualslide/main.c): core 0 fills
 *                           three shared 1 KB buffers with a known pattern and
 *                           hands them to core 1 through two queues, core 1
 *                           streams them to the display on the JA SPI. The
 *                           testbench captures every byte (and whether it was a
 *                           command or data, from the DC pin) on the wire.
 *
 *   +MODE=5  dualcore_sd:   the real SD driver (fw/devices/sdspi/sdspi.c) reading
 *                           blocks from a behavioral SPI-mode card
 *                           (sim/sdcard_model.v) on SPI1, through the SPI
 *                           block's RXN/RXW burst path, with the CPU running
 *                           from flash and stalling on cache misses as it does
 *                           on the board; core 1 only idles (see sd_test.c).
 *
 * How it boots. The app image is loaded straight into the flash model (at its
 * physical offset, as the .hex says), and the first two words of the boot ROM
 * are overwritten with a jump to the app's entry, 0x08001000 -- what the
 * bootloader does after its UART window. That skips the bootloader's 2 s
 * (100 M cycle) wait for a sync burst, which simisp already tests, and costs
 * nothing else: core 0 then runs the real app's Reset_Handler from the real
 * flash model through its real cache, and everything core 1 executes -- its
 * reset vector, the stub at 0x1FFF1F00, the rest of the ROM image -- is the
 * unmodified bootloader.hex.
 *
 * What it checks, besides the firmware's own verdict on the LEDs (0x600D
 * pass, 0xE0nn the failed check):
 *   both modes
 *   - core 1's very first fetch is the stub's address, and until it reaches the
 *     flash window it touches nothing but the boot ROM and the two IPC
 *     registers the stub uses (C1_STATUS written 1, CORE1_ENTRY read), never
 *     the UART, SPICFG or any other shared slave;
 *   - neither core traps or records a bus fault;
 *   - every read through either boot ROM port returns the array's word, and
 *     both ports were used in the same cycle at least once;
 *   - core 1 is held again at the end of mode 1, and in no mode made a
 *     shared-slave access to anything but the IPC block, the mailbox RAM, the
 *     boot ROM and the peripherals it was given (mode 0 JA_GPIO, mode 1 SPI,
 *     mode 2 the LEDs and JA_GPIO): a refused access never reaches a slave's
 *     arbiter;
 *   - the refusals are counted where they happen, on each tile's
 *     ext_unmapped with its ready: mode 0 core 1 twice per round (its read
 *     and write of the LED register) and core 0 never, mode 1 neither, mode 2
 *     core 0 twice and core 1 five times (see own_test.c); BUSFAULT's own
 *     interrupt line is raised only by the tiles that were refused.
 *   mode 0
 *   - in the RAMs themselves: the non-shared global dc_private differs between
 *     the cores (tile 0's BRAM holds core 0's value, tile 1's core 1's), the
 *     pattern core 1 wrote is in the mailbox RAM, and the .shared variable
 *     still holds its initialiser (core 0's start-up copied it);
 *   - core 1 pushed exactly two FIFO words (one per round), both the expected
 *     one.
 *   mode 1
 *   - the SPI wire carries whole bytes only (a multiple of 8 clock edges), all
 *     of core 1's byte 0x3C and then core 0's 0xA5 exactly once and last, so the
 *     stop let the byte in flight finish and core 0's byte was really sent;
 *   - the stop actually had to wait (CORE1_RUN's STOPPING state was seen), so
 *     the test exercised the case it exists for.
 *   mode 4
 *   - the wire carries exactly, in order, for each of 4 frames: the three
 *     address-window commands (CASET 0x2A, RASET 0x2B, RAMWR 0x2C, each with
 *     its parameters as data) and then 5000 data bytes equal to the pattern --
 *     so no chunk was lost, duplicated, reordered or drawn before it was
 *     filled, and nothing else was sent;
 *   - core 1 reached only the IPC block, the mailbox RAM, the SPI and JA_GPIO
 *     blocks; core 0 was never refused and never granted access to either
 *     display block; neither core recorded a bus fault.
 * The comparison constants are repeated from the firmware sources.
 */

`timescale 1ns / 1ps

module tb_dual #(
    parameter BOOTROM_INIT = ""      /* rtl/bootrom.v $readmemh image; set via -G */
) ();

    localparam integer CLK_PERIOD = 20;                 /* 50 MHz */

    reg clk    = 1'b0;
    reg resetn = 1'b0;

    always #(CLK_PERIOD / 2) clk = ~clk;

    /* ---------------- DUT and flash ---------------- */

    wire        trap;
    wire [15:0] leds;
    wire [ 7:0] seg_n;
    wire [ 3:0] an_n;
    wire        ser_tx;
    wire        spi_sck, spi_mosi, spi_cs_n;
    wire        spi1_sck, spi1_mosi, spi1_cs_n;
    wire        spi1_miso;
    wire        ja_gpio_dc, ja_gpio_rst;
    wire        i2c_scl_oe, i2c_sda_oe;

    wire flash_csb, flash_clk;
    wire io0_oe, io1_oe, io2_oe, io3_oe;
    wire io0_do, io1_do, io2_do, io3_do;
    wire [3:0] dq;

    reg [15:0] sw  = 16'b0;
    reg [ 3:0] btn = 4'b0;

    soc #(
        .BOOTROM_INIT (BOOTROM_INIT),
        .GPIO_SAMPLE_CYCLES (64)    /* a short debounce: mode 2 raises an edge on each input */
    ) dut (
        .clk    (clk),
        .resetn (resetn),
        .trap   (trap),
        .leds   (leds),
        .seg_n  (seg_n),
        .an_n   (an_n),
        .sw     (sw),
        .btn    (btn),
        .ser_tx (ser_tx),
        .ser_rx (1'b1),

        .spi_sck  (spi_sck),  .spi_mosi (spi_mosi), .spi_miso (1'b0), .spi_cs_n (spi_cs_n),
        .spi1_sck (spi1_sck), .spi1_mosi (spi1_mosi), .spi1_miso (spi1_miso), .spi1_cs_n (spi1_cs_n),
        .ja_gpio_dc (ja_gpio_dc), .ja_gpio_rst (ja_gpio_rst),
        .i2c_scl_oe (i2c_scl_oe), .i2c_sda_oe (i2c_sda_oe), .i2c_sda_i (1'b1),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (io0_oe), .flash_io1_oe (io1_oe),
        .flash_io2_oe (io2_oe), .flash_io3_oe (io3_oe),
        .flash_io0_do (io0_do), .flash_io1_do (io1_do),
        .flash_io2_do (io2_do), .flash_io3_do (io3_do),
        .flash_io0_di (dq[0]),  .flash_io1_di (dq[1]),
        .flash_io2_di (dq[2]),  .flash_io3_di (dq[3])
    );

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

    /* ---------------- SD card on SPI1 (mode 5) ---------------- */

    /* A behavioral SPI-mode card (sim/sdcard_model.v). Idle in every other
     * mode: nothing there touches SPI1, and with CS high it only drives MISO
     * high. */
    sdcard_model sd (
        .sck  (spi1_sck),
        .mosi (spi1_mosi),
        .cs_n (spi1_cs_n),
        .miso (spi1_miso)
    );

    /* ---------------- plusargs and image loading ---------------- */

    integer      mode;
    string       app_hex;
    reg [31:0]   priv_addr, pattern_addr, shinit_addr, cnt_addr;
    integer      errors = 0;

    task fail;
        input [8*100-1:0] msg;
        begin
            $display("  FAIL: %0s", msg);
            errors = errors + 1;
        end
    endtask

    initial begin
        if (!$value$plusargs("MODE=%d", mode)) mode = 0;
        if (!$value$plusargs("APP=%s", app_hex)) begin
            $display("tb_dual: +APP=<hex image> is required");
            $finish;
        end
        if (!$value$plusargs("PRIV=%h", priv_addr))       priv_addr = 0;
        if (!$value$plusargs("PATTERN=%h", pattern_addr)) pattern_addr = 0;
        if (!$value$plusargs("SHINIT=%h", shinit_addr))   shinit_addr = 0;
        if (!$value$plusargs("CNT=%h", cnt_addr))         cnt_addr = 0;

        /* spiflash_rw fills its array with 0xFF in its own initial block;
         * wait a step so the image lands after it. */
        #1;
        $readmemh(app_hex, flash_model.memory);

        /* lui t0, 0x08001 ; jalr x0, 0(t0) -- the bootloader's final jump to
         * APP_ENTRY_ADDR (see the header). Words 0 and 1 of the ROM only:
         * core 1's stub is at the other end. */
        dut.brom.mem[0] = 32'h080012b7;
        dut.brom.mem[1] = 32'h00028067;

        #(10 * CLK_PERIOD);
        resetn = 1'b1;
    end

    /* ---------------- observers ---------------- */

    localparam [31:0] STUB_ADDR     = 32'h1FFF_1F00;
    localparam [31:0] IPC_C1_STATUS = 32'h4003_0408;
    localparam [31:0] IPC_C1_ENTRY  = 32'h4003_0400;
    localparam [31:0] FLASH_BASE    = 32'h0800_0000;

    /* tile 1's first fetch, and its accesses until it reaches the flash */
    reg        c1_started_fetch = 1'b0;
    reg        c1_in_app        = 1'b0;   /* has fetched from the flash window */
    reg        c1_wrote_status  = 1'b0;
    reg        c1_read_entry    = 1'b0;
    integer    c1_stub_accesses = 0;

    /* boot ROM ports */
    integer    rom0_reads = 0, rom1_reads = 0, rom_both = 0, rom_bad = 0;

    /* mailbox, FIFO and shared-slave use by core 1 */
    reg [11:0] c1_used = 12'b0;           /* bit i: slave i granted to core 1 (dut.S_* numbering) */
    integer    c0_spi_grants = 0;         /* the same for the JA SPI block (mode 4) */
    integer    c0_ja_grants = 0;          /* shared-slave grants to core 0 at JA_GPIO once the ownership is locked */
    integer    t0_refused = 0, t1_refused = 0;   /* accesses answered with ext_unmapped, per tile */
    integer    led_collisions = 0;        /* cycles both tiles asked for the LED block at once */
    integer    irq_checks = 0;
    reg [15:0] leds_q = 16'h0;
    integer    irq_wait = 0;
    reg [ 3:0] irq_want;
    integer    c1_fifo_pushes = 0, c1_fifo_bad = 0;
    integer    stopping_cycles = 0;
    reg        seen_trap0 = 1'b0, seen_trap1 = 1'b0, seen_bf0 = 1'b0, seen_bf1 = 1'b0;

    always @(posedge clk) if (resetn) begin
        /* core 1's very first instruction fetch */
        if (!c1_started_fetch && dut.tile1.mem_valid && dut.tile1.mem_instr) begin
            c1_started_fetch <= 1'b1;
            if (dut.tile1.mem_addr !== STUB_ADDR) begin
                $display("  core 1's first fetch is 0x%08x, not the stub", dut.tile1.mem_addr);
                errors = errors + 1;
            end
        end
        if (dut.tile1.mem_valid && dut.tile1.mem_instr && dut.tile1.flash_sel)
            c1_in_app <= 1'b1;

        /* until then, only the ROM and the two IPC registers the stub uses */
        if (!c1_in_app && dut.tile1.mem_valid && dut.tile1.mem_ready && dut.tile1.ext_sel) begin
            c1_stub_accesses = c1_stub_accesses + 1;
            if (dut.tile1.mem_addr[31:13] == 19'h0FFF8) begin
                /* boot ROM */
            end else if (dut.tile1.mem_addr == IPC_C1_STATUS && |dut.tile1.mem_wstrb) begin
                c1_wrote_status <= (dut.tile1.mem_wdata == 32'h1);
                if (dut.tile1.mem_wdata != 32'h1) fail("the stub wrote C1_STATUS with something other than 1");
            end else if (dut.tile1.mem_addr == IPC_C1_ENTRY && !(|dut.tile1.mem_wstrb)) begin
                c1_read_entry <= 1'b1;
            end else begin
                $display("  core 1 stub touched 0x%08x", dut.tile1.mem_addr);
                errors = errors + 1;
            end
        end

        /* both ROM ports return the array's word */
        if (dut.t0_rom_ready && !(|dut.t0_ext_wstrb)) begin
            rom0_reads = rom0_reads + 1;
            if (dut.rom_rdata0 !== dut.brom.mem[dut.t0_ext_addr[12:2]]) rom_bad = rom_bad + 1;
        end
        if (dut.t1_rom_ready && !(|dut.t1_ext_wstrb)) begin
            rom1_reads = rom1_reads + 1;
            if (dut.rom_rdata1 !== dut.brom.mem[dut.t1_ext_addr[12:2]]) rom_bad = rom_bad + 1;
        end
        if (dut.t0_rom_sel && dut.t1_rom_sel) rom_both = rom_both + 1;

        /* which shared slaves core 1 was ever granted (checked against what it was given) */
        c1_used <= c1_used | (dut.s_valid & dut.s_master);
        if (dut.ipc_access_lock && dut.s_valid[dut.S_JA_GPIO] && !dut.s_master[dut.S_JA_GPIO]) c0_ja_grants = c0_ja_grants + 1;
        if (dut.ipc_access_lock && dut.s_valid[dut.S_SPI] && !dut.s_master[dut.S_SPI]) c0_spi_grants = c0_spi_grants + 1;

        /* refusals, where the SoC answers them */
        if (dut.t0_ext_valid && dut.t0_ext_ready && dut.t0_ext_unmapped) t0_refused = t0_refused + 1;
        if (dut.t1_ext_valid && dut.t1_ext_ready && dut.t1_ext_unmapped) t1_refused = t1_refused + 1;

        if (dut.t0_hit[dut.S_LED] && dut.t1_hit[dut.S_LED]) led_collisions = led_collisions + 1;

        /* mode 2: the testbench raises one pin of each input when the firmware
         * says its edge detection is armed (0x7F00), and looks at the two
         * tiles' IRQ 3 / IRQ 4 lines a while after the firmware shows a route
         * value (0x7000 | route; 0x7100 = switch to both, button to none) */
        leds_q <= leds;
        if (mode == 2 && leds !== leds_q) begin
            if (leds == 16'h7F00) begin sw <= 16'h0001; btn <= 4'h1; end
            if (leds[15:9] == 7'h38 && leds[7:4] == 4'h0) begin
                irq_want <= leds[8] ? 4'b0011 : leds[3:0];
                irq_wait <= 150;
            end
        end
        if (irq_wait > 0) begin
            irq_wait <= irq_wait - 1;
            if (irq_wait == 1) begin
                irq_checks <= irq_checks + 1;
                if ({dut.tile1_irq[4], dut.tile0_irq[4], dut.tile1_irq[3], dut.tile0_irq[3]} !== irq_want) begin
                    $display("  IRQ lines {btn1 btn0 sw1 sw0} = %b, expected %b",
                             {dut.tile1_irq[4], dut.tile0_irq[4], dut.tile1_irq[3], dut.tile0_irq[3]}, irq_want);
                    fail("an interrupt line does not follow IRQ_ROUTE");
                end
            end
        end

        if (dut.ipc_i.push && dut.ipc_i.master) begin
            c1_fifo_pushes = c1_fifo_pushes + 1;
            if (dut.ipc_i.wdata !== 32'hC1F1_0001) c1_fifo_bad = c1_fifo_bad + 1;
        end

        if (dut.core1_stopping) stopping_cycles = stopping_cycles + 1;

        /* each reported once, not on every cycle it stays true */
        if (trap && !seen_trap0)                   begin seen_trap0 <= 1'b1; fail("core 0 trapped"); end
        if (dut.tile1_trap && !seen_trap1)         begin seen_trap1 <= 1'b1; fail("core 1 trapped"); end
        /* a recorded fault is a failure unless the mode refuses accesses on purpose
         * (see the header): mode 0 core 1, mode 2 both */
        if (dut.tile0.busfault_irq && !seen_bf0) begin
            seen_bf0 <= 1'b1;
            if (mode != 2) fail("core 0 recorded a bus fault");
        end
        if (dut.tile1.busfault_irq && !seen_bf1) begin
            seen_bf1 <= 1'b1;
            if (mode == 1 || mode == 4) fail("core 1 recorded a bus fault");
        end
    end

    /* SPI wire (Pmod JA): one bit per rising SCK edge (mode 0), MSB first */
    reg [7:0]  spi_sr = 8'h00;
    integer    spi_edges = 0;
    integer    spi_n = 0;
    reg [7:0]  spi_bytes [0:4095];

    /* The panel samples MOSI at the rising SCK edge; the FIFO engine's
     * seamless reload updates the shift register on that very clk edge,
     * so reading the combinational MOSI from inside a @(posedge spi_sck)
     * block races the reload (Verilator commits both updates in the same
     * timestep) -- each byte's last bit then reads back as the NEXT
     * byte's bit 7. Sampling MOSI half a clk earlier, at the negedge,
     * takes the value that was stable before the edge -- exactly what
     * real silicon sees -- and has no race with anything that moves on
     * the posedge. Both captures below use it. */
    reg mosi_q = 1'b0;
    always @(negedge clk) mosi_q = spi_mosi;

    always @(posedge spi_sck) begin
        spi_sr    = {spi_sr[6:0], mosi_q};
        spi_edges = spi_edges + 1;
        if (spi_edges % 8 == 0) begin
            if (spi_n < 4096) spi_bytes[spi_n] = spi_sr;
            spi_n = spi_n + 1;
        end
    end

    /* Mode 4: the display's SPI bus as the panel sees it. Mode 3 (CPOL=1,
     * CPHA=1): the clock idles high and the panel samples MOSI on the rising
     * edge, MSB first. Only edges with the chip select asserted count, since
     * spi_init() itself moves the idle level of SCK (a rising edge with no
     * byte behind it). DC low = a command byte, high = data. */
    reg [7:0]  dsl_sr = 8'h00;
    integer    dsl_bits = 0;
    integer    dsl_n = 0;
    reg [7:0]  dsl_byte [0:32767];
    reg        dsl_dc   [0:32767];

    always @(posedge spi_sck) if (!spi_cs_n) begin
        dsl_sr   = {dsl_sr[6:0], mosi_q};
        dsl_bits = dsl_bits + 1;
        if (dsl_bits == 8) begin
            if (dsl_n < 32768) begin dsl_byte[dsl_n] = dsl_sr; dsl_dc[dsl_n] = ja_gpio_dc; end
            dsl_n    = dsl_n + 1;
            dsl_bits = 0;
        end
    end
    always @(posedge spi_cs_n) if (dsl_bits != 0) begin
        $display("  SPI: chip select released in the middle of a byte");
        errors = errors + 1;
        dsl_bits = 0;
    end

    /* dualslide's pattern: byte at offset o of frame f (repeated from
     * fw/examples/dualslide/main.c's ds_pattern()). */
    function [7:0] dsl_pattern;
        input integer f;
        input integer o;
        reg [31:0] t;
        begin
            t = f * 53 + o * 31 + (o >> 8) * 17 + 1;
            dsl_pattern = t[7:0];
        end
    endfunction

    localparam integer DSL_FRAMES      = 4;
    localparam integer DSL_FRAME_BYTES = 5000;

    integer dsl_i, dsl_f, dsl_o, dsl_bad;

    /* One expected (dc, byte) pair at position dsl_i. */
    task dsl_expect;
        input        dc;
        input [7:0]  b;
        begin
            if (dsl_i >= dsl_n || dsl_byte[dsl_i] !== b || dsl_dc[dsl_i] !== dc) begin
                if (dsl_bad < 5)
                    $display("  wire byte %0d: expected %s 0x%02x, got %s 0x%02x", dsl_i,
                             dc ? "data" : "cmd ", b,
                             (dsl_i < dsl_n && dsl_dc[dsl_i]) ? "data" : "cmd ",
                             (dsl_i < dsl_n) ? dsl_byte[dsl_i] : 8'hxx);
                dsl_bad = dsl_bad + 1;
            end
            dsl_i = dsl_i + 1;
        end
    endtask

    /* ---------------- run and verdict ---------------- */

    localparam integer TIMEOUT_CYCLES = 6_000_000;   /* 120 ms: far above either image */

    integer cyc = 0;
    integer k;
    integer n_cA5;
    integer run_cycles;          /* mode 3's 20000 mutex rounds need more room */
    reg     done;
    reg [31:0] v;

    initial begin : run
        done = 1'b0;
        run_cycles = (mode == 3) ? 60_000_000 : (mode == 4) ? 40_000_000 : (mode == 5) ? 60_000_000 : TIMEOUT_CYCLES;
        wait (resetn);
        while (!done && cyc < run_cycles) begin
            @(posedge clk);
            cyc = cyc + 1;
            if (leds == 16'h600D || leds[15:12] == 4'hE) done = 1'b1;
        end
        /* a little longer: core 1's last stores, the last SPI byte */
        repeat (20000) @(posedge clk);

        if (!done) begin
            $display("  firmware never reported; last LEDs %04x", leds);
            fail("timeout: the firmware never reported");
        end
        else if (leds != 16'h600D)
            $display("  firmware reported failure 0x%04x", leds);
        if (leds != 16'h600D) errors = errors + 1;

        if (!c1_started_fetch) fail("core 1 never fetched anything");
        if (!c1_wrote_status)  fail("core 1's stub never set C1_STATUS.started");
        if (!c1_read_entry)    fail("core 1's stub never read CORE1_ENTRY");
        if (!c1_in_app)        fail("core 1 never reached the flash window");
        if (rom_bad != 0)      fail("a boot ROM port returned the wrong word");
        if (rom1_reads == 0)   fail("tile 1 never read the boot ROM through port 1");
        if (mode == 0 && (c1_used & ~(12'h800 | 12'h400 | 12'h080)))
            fail("core 1 reached a slave it was not given (mode 0: JA_GPIO only)");
        if (mode == 1 && (c1_used & ~(12'h800 | 12'h400 | 12'h020)))
            fail("core 1 reached a slave it was not given (mode 1: SPI only)");
        if (mode == 2 && (c1_used & ~(12'h800 | 12'h400 | 12'h080 | 12'h002)))
            fail("core 1 reached a slave it was not given (mode 2: LED and JA_GPIO)");
        if (mode == 4 && (c1_used & ~(12'h800 | 12'h400 | 12'h080 | 12'h020)))
            fail("core 1 reached a slave it was not given (mode 4: SPI and JA_GPIO only)");
        if (mode == 4 && !(c1_used[dut.S_SPI] && c1_used[dut.S_JA_GPIO]))
            fail("core 1 did not use both display blocks");
        if (mode == 3 && (c1_used & ~(12'h800 | 12'h400)))
            fail("core 1 reached a slave it was not given (mode 3: IPC and mailbox only)");
        if (mode == 5 && (c1_used & ~(12'h800 | 12'h400)))
            fail("core 1 reached a slave it was not given (mode 5: IPC and mailbox only)");
        if ((mode == 0 || mode == 2) && !c1_used[dut.S_JA_GPIO]) fail("core 1 never used the JA_GPIO block it was given");
        if (mode == 1 && !c1_used[dut.S_SPI])     fail("core 1 never used the SPI block");
        $display("  refusals: core 0 %0d, core 1 %0d; slaves granted to core 1 (bit = slave): %b",
                 t0_refused, t1_refused, c1_used);
        $display("  boot ROM reads: port0 %0d, port1 %0d, both ports in one cycle %0d times; core 1 stub accesses %0d",
                 rom0_reads, rom1_reads, rom_both, c1_stub_accesses);

        if (mode == 0) begin
            if (rom0_reads == 0)  fail("tile 0 never read the boot ROM through port 0 (the app's overlap reads)");
            if (rom_both == 0)    fail("the two boot ROM ports were never used in the same cycle");

            v = dut.tile0.ram.mem[(priv_addr - 32'h2000_0000) >> 2];
            if (v !== 32'hC0C0_C0C0) fail("core 0's copy of dc_private is not 0xC0C0C0C0");
            v = dut.tile1.ram.mem[(priv_addr - 32'h2000_0000) >> 2];
            if (v !== 32'hC1C1_C1C1) fail("core 1's copy of dc_private is not 0xC1C1C1C1 (its own BRAM)");
            v = dut.mbox.mem[(pattern_addr - 32'h6000_0000) >> 2];
            if (v !== 32'hA5A5_C3C3) fail("the pattern is not in the mailbox RAM");
            v = dut.mbox.mem[(shinit_addr - 32'h6000_0000) >> 2];
            if (v !== 32'h5EED_1234) fail("the .shared variable lost its initial value");
            if (t0_refused != 0)     fail("core 0 was refused an access");
            if (t1_refused != 4)     fail("core 1 was not refused exactly its two accesses per round");
            if ({ja_gpio_rst, ja_gpio_dc} !== 2'b10) fail("the JA_GPIO pins are not core 1's value");
            if (!seen_bf1 || seen_bf0) fail("BUSFAULT lines: core 1's must be raised and core 0's not");
            if (c1_fifo_pushes != 2) fail("core 1 did not push exactly two FIFO words");
            if (c1_fifo_bad != 0)    fail("core 1 pushed an unexpected FIFO word");
            $display("  dc_private: core 0 %08x, core 1 %08x; pattern %08x; .shared %08x; core 1 FIFO pushes %0d",
                     dut.tile0.ram.mem[(priv_addr - 32'h2000_0000) >> 2],
                     dut.tile1.ram.mem[(priv_addr - 32'h2000_0000) >> 2],
                     dut.mbox.mem[(pattern_addr - 32'h6000_0000) >> 2],
                     dut.mbox.mem[(shinit_addr - 32'h6000_0000) >> 2], c1_fifo_pushes);
        end else if (mode == 1) begin
            if (t0_refused != 0 || t1_refused != 0) fail("an access was refused in the stop test");
            n_cA5 = 0;
            for (k = 0; k < spi_n && k < 4096; k = k + 1)
                if (spi_bytes[k] == 8'hA5) n_cA5 = n_cA5 + 1;
            $display("  SPI: %0d bytes (%0d clock edges), last 0x%02x, 0xA5 count %0d, stop waited %0d cycles",
                     spi_n, spi_edges, spi_bytes[spi_n - 1], n_cA5, stopping_cycles);
            if (spi_edges % 8 != 0) fail("a partial byte went out on the SPI wire");
            if (spi_n < 2)          fail("fewer than two bytes on the SPI wire");
            if (spi_bytes[spi_n - 1] !== 8'hA5) fail("core 0's byte is not the last on the SPI wire");
            if (n_cA5 != 1)         fail("core 0's byte did not go out exactly once");
            for (k = 0; k < spi_n - 1 && k < 4096; k = k + 1)
                if (spi_bytes[k] !== 8'h3C) fail("a byte before core 0's is not core 1's 0x3C");
            if (stopping_cycles == 0) fail("the stop never had to wait: core 1 was not mid-transfer");
            if (dut.core1_run)      fail("core 1 is still released after the stop");
        end else if (mode == 2) begin
            if (t0_refused != 2)    fail("core 0 was not refused exactly its read and write of JA_GPIO");
            if (t1_refused != 5)    fail("core 1 was not refused exactly its five accesses");
            if (c0_ja_grants != 0)  fail("a refused JA_GPIO access of core 0 reached the slave");
            if (irq_checks != 17)   fail("not every IRQ route value was checked");
            if (led_collisions == 0) fail("the two cores never asked for the LED block in the same cycle");
            if ({ja_gpio_rst, ja_gpio_dc} !== 2'b10) fail("the JA_GPIO pins are not core 1's value");
            if (!seen_bf0 || !seen_bf1) fail("both BUSFAULT lines must have been raised");
            $display("  IRQ route values checked %0d; both cores asked for the LEDs in one cycle %0d times",
                     irq_checks, led_collisions);
        end else if (mode == 4) begin
            if (t0_refused != 0 || t1_refused != 0) fail("an access was refused in the slideshow test");
            if (c0_ja_grants != 0 || c0_spi_grants != 0) fail("core 0 reached a display block");
            if (seen_bf0 || seen_bf1) fail("a core recorded a bus fault");
            dsl_i = 0;
            dsl_bad = 0;
            for (dsl_f = 0; dsl_f < DSL_FRAMES; dsl_f = dsl_f + 1) begin
                dsl_expect(1'b0, 8'h2A);                     /* CASET, x 0..239 */
                dsl_expect(1'b1, 8'h00); dsl_expect(1'b1, 8'h00);
                dsl_expect(1'b1, 8'h00); dsl_expect(1'b1, 8'hEF);
                dsl_expect(1'b0, 8'h2B);                     /* RASET, y 0..239 */
                dsl_expect(1'b1, 8'h00); dsl_expect(1'b1, 8'h00);
                dsl_expect(1'b1, 8'h00); dsl_expect(1'b1, 8'hEF);
                dsl_expect(1'b0, 8'h2C);                     /* RAMWR */
                for (dsl_o = 0; dsl_o < DSL_FRAME_BYTES; dsl_o = dsl_o + 1)
                    dsl_expect(1'b1, dsl_pattern(dsl_f, dsl_o));
            end
            $display("  display SPI: %0d bytes on the wire, %0d expected; %0d mismatches; core 0 grants to the display blocks %0d",
                     dsl_n, dsl_i, dsl_bad, c0_ja_grants + c0_spi_grants);
            if (dsl_bad != 0)   fail("the SPI stream differs from the expected frames");
            if (dsl_n != dsl_i) fail("the SPI stream has the wrong length (bytes lost, duplicated or extra)");
        end else if (mode == 5) begin
            /* the SD driver against the modelled card: the firmware verified
             * every block's contents itself (0x600D); what only the testbench
             * can see is the card's side -- the stream must have continued
             * where the driver says it does (one CMD18 per fresh stream, none
             * for a continuation) and been closed exactly as often as it was
             * opened, and no command may have gone in while a read was open
             * or into a response's busy bytes. */
            if (t0_refused != 0 || t1_refused != 0) fail("an access was refused in the SD test");
            if (seen_bf0 || seen_bf1) fail("a core recorded a bus fault");
            $display("  SD card: CMD18 x%0d (expect 3), CMD17 x%0d (expect 1), CMD12 x%0d (expect 3), violations %0d",
                     sd.n18, sd.n17, sd.n12, sd.violations);
            if (sd.n18 != 3)         fail("the card saw the wrong number of CMD18s (stream not continued or not reopened)");
            if (sd.n17 != 1)         fail("the card saw the wrong number of CMD17s");
            if (sd.n12 != 3)         fail("the card saw the wrong number of CMD12s (stream not closed)");
            if (sd.violations != 0)  fail("the driver broke a card protocol rule");
        end else begin
            /* mode 3: the counter is the point. It is the shared state two
             * cores take turns on through the SDK's mutex; a run where both
             * held it at once loses read-modify-write updates and comes up
             * short of 20000. Neither core may have been refused anything:
             * core 1 gets no peripheral here, and both may always reach the
             * IPC block and the mailbox RAM. */
            if (t0_refused != 0 || t1_refused != 0) fail("an access was refused in the sync test");
            v = dut.mbox.mem[(cnt_addr - 32'h6000_0000) >> 2];
            if (v !== 32'd20000) fail("the mutex-protected counter is not exactly 20000");
            $display("  mutex-protected counter %0d (expect 20000); refusals: core 0 %0d, core 1 %0d",
                     v, t0_refused, t1_refused);
        end

        $display("");
        if (errors == 0) $display("RESULT: PASS");
        else             $display("RESULT: FAIL (%0d error(s))", errors);
        $finish;
    end

endmodule
