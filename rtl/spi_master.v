/* Memory-mapped SPI master for an external device on a Pmod port, decoded at
 * SPI_BASE = 0x4002_1000 (rtl/soc.v). Register map and rationale:
 * docs/peripherals.md, "SPI master (Pmod JA)". CPOL/CPHA/CS only -- an attached
 * device's other control pins (e.g. a display's DC/RST) are not part of
 * this block, see rtl/gpio_out.v.
 *
 * This is unrelated to rtl/vendor/spimemio.v, which is wired dedicated to
 * the onboard boot flash and its own XIP/bitbang modes -- this block talks
 * to whatever is plugged into the Pmod header.
 *
 * Interface mirrors rtl/vendor/simpleuart.v's reg_*_we/di/do style
 * (independently-selected registers) rather than gpio_in.v's single sel+addr
 * style, because that is what lets each register offset stay a separate
 * small decode in rtl/soc.v (see the UART_BASE+0x8 precedent there and in
 * docs/memory-map.md).
 *
 * Registers (each an individually decoded 4 B window in rtl/soc.v):
 *
 *   +0x0  DIV    RW  clock divider: SCK = clk / (2*(DIV+1)). DIV=0 -> clk/2
 *                    (25 MHz at the SoC's 50 MHz, the same rate spimemio
 *                    drives the boot flash at). Byte-strobed like
 *                    simpleuart's cfg_divider. Reset 0.
 *   +0x4  CTRL   RW  bit0 CPOL, bit1 CPHA (standard SPI mode 0-3), bit2 CS
 *                    (1 = assert chip select -- drives spi_cs_n low). Bits
 *                    31:3 reserved, read 0. Reset 0 (mode 0, CS deasserted).
 *                    An attached display's DC/RST control pins are NOT here
 *                    any more -- they are plain GPIO, unrelated to the SPI
 *                    protocol this block shifts, and live in rtl/gpio_out.v
 *                    instead (JA_GPIO in rtl/soc.v).
 *   +0x8  DATA   RW  write: shift wdata[7:0] out MSB-first while shifting a
 *                    byte in from spi_miso; the bus stalls (reg_data_wait,
 *                    wired to hold mem_ready low in rtl/soc.v) until the
 *                    8-bit transfer completes -- the same blocking contract
 *                    simpleuart's DATA register has for transmit. Read: pops
 *                    one byte from the RX FIFO when it has one, else returns
 *                    the last byte shifted in (rx_sr), combinational, no
 *                    stall -- the byte-path equivalent of one RXW word when
 *                    the FIFO is empty, which is the only case the byte path
 *                    ever hits (see "two paths" below).
 *   +0xC  STATUS RO  bit0 busy (engine shifting, or TX FIFO nonempty, or an
 *                    RXN count outstanding), bits[12:7] TX FIFO byte count,
 *                    bits[21:16] RX FIFO byte count, the rest read 0. This
 *                    is the slot the original design reserved -- it was
 *                    deliberately undecoded (BUSFAULT) until this FIFO/burst
 *                    revision filled it, exactly like UART_BASE+0x8 still is.
 *   +0x10 TXW    W   write: push 4 bytes into the TX FIFO, wdata[7:0] first
 *                    (memory order of a little-endian lw, so firmware copies
 *                    a word straight out of a buffer). The bus stalls
 *                    (reg_txw_wait) until all 4 bytes are queued. While the
 *                    FIFO has room the store costs ~5 clocks total; only
 *                    when the FIFO is full does it wait for the engine to
 *                    drain -- the CPU runs ahead and the wire never gaps.
 *   +0x14 RXN    W   write: clock wdata[15:0] more bytes in (MOSI held 0xFF
 *                    -- an SD card's data-dummy, a display's don't-care),
 *                    pushing each received byte onto the RX FIFO; clears the
 *                    RX FIFO first, so a stale byte can never be read as
 *                    payload. Returns immediately (no stall). The engine only
 *                    starts a byte when the RX FIFO has room for its
 *                    response, so a consumer that is slow (or stalled by a
 *                    cache miss) parks the stream instead of losing bytes:
 *                    the consumer's RXW reads pace the engine.
 *   +0x18 RXW    R   read: pop 4 bytes off the RX FIFO, first byte in
 *                    wdata[7:0] (memory order again). The bus stalls
 *                    (reg_rxw_wait) until 4 bytes are queued -- normally one
 *                    wait, since the engine fills a byte every 16 clocks and
 *                    the CPU consumes a word in fewer. Reads must stay within
 *                    the RXN count: past it the FIFO only ever empties, and
 *                    an RXW against an empty, done engine would stall
 *                    forever. A trailing 2-byte CRC is therefore consumed
 *                    with two DATA reads, not one RXW.
 *
 * ---------------- two paths, and the rule that keeps them apart ----------
 *
 * The byte path (DATA) and the burst path (TXW/RXN/RXW) are two sources for
 * the same shift engine, and each received byte lands in exactly one place:
 *
 *   - a byte started by a DATA write sends its response to rx_sr only (the
 *     DATA read then returns it, no FIFO involvement) -- command/token
 *     traffic stays byte-for-byte identical to the pre-FIFO block;
 *   - a byte started by the FIFO engine (TXW queued, or an RXN dummy)
 *     sends its response to the RX FIFO.
 *
 * A per-byte "source" bit (cur_fifo) picked at start tracks which. The two
 * must not be mixed inside one CS window: a DATA write issued while the
 * FIFO path is streaming is not started by this hardware (the write's ack
 * comes at the next byte boundary with the byte never sent) -- all firmware
 * here keeps DATA writes to command windows and TXW/RXN to data windows.
 * RXW/DATA reads likewise: a stream's bytes all come from the same RXN
 * count, so RXW stays inside it and DATA only pops what the byte path (or a
 * trailing RXN) produced.
 *
 * ---------------- transfer state machine ----------------
 * IDLE -> SHIFT -> DONE -> IDLE, exactly one cycle in DONE. This shape
 * (rather than a single busy flip-flop) is what keeps a DATA write latching
 * the shift register exactly once even though the CPU holds reg_data_we
 * asserted for the whole stalled transaction:
 *
 *   - `start` (load tx_sr, enter SHIFT) fires only while state==IDLE, so it
 *     cannot refire on any of the SHIFT cycles that follow even though
 *     reg_data_we stays high throughout.
 *   - `reg_data_wait` is high whenever a write is outstanding and
 *     state != DONE, so mem_ready first reads 1 on the DONE cycle --  the
 *     single cycle picorv32's mem_valid && mem_ready fires for this
 *     transfer (see rtl/soc.v's busfault comment for why that is exactly
 *     one cycle, never two).
 *   - DONE unconditionally reverts to IDLE the following cycle, by which
 *     point mem_valid has already dropped (the core deasserts it
 *     synchronously the cycle mem_ready was observed), so `start` never
 *     sees a stale reg_data_we against a fresh IDLE state from the same
 *     transaction -- no double-shift.
 *
 * FIFO- and RXN-sourced bytes skip DONE entirely: on a byte's last edge the
 * next byte (if one is queued) is taken and the state stays SHIFT -- no IDLE, no
 * DONE, so the wire runs one byte every 16 clocks with no gap at all. With CPHA=0
 * it is loaded into tx_sr on that edge (a shift edge, where MOSI may move); with
 * CPHA=1 the last edge is the SAMPLING one, and MOSI must not move on it, so the
 * byte is staged and its first bit goes out on the next edge (stage_sr/pend_load),
 * half a period later. See "MOSI never changes on the edge ..." in
 * docs/peripherals.md. Only a CPU-sourced (DATA) byte pays the DONE cycle,
 * because the DATA write's blocking contract above is defined on it.
 *
 * ---------------- SPI mode ----------------
 * CPOL only sets the idle level of spi_sck and, through that, which
 * physical direction each toggle is; it does not change the sample/shift
 * order, so sck_r simply toggles once per tick regardless of CPOL and the
 * idle level (driven straight from CTRL.CPOL while not shifting) supplies
 * the polarity. CPHA picks the order within each toggle pair: CPHA=0
 * samples on the first edge of a bit period and shifts the next bit out on
 * the second; CPHA=1 shifts on the first edge and samples on the second.
 * With edge_cnt counting all 16 edges of the 8-bit transfer (2 per bit),
 * that is exactly `is_shift_edge = (edge_cnt[0] != CPHA)`.
 *
 * tx_sr is preloaded with the whole outgoing byte at `start` (so MOSI
 * already presents bit 7 before the first edge, required for CPHA=0, which
 * samples the far end on that very first edge) and shifts left one bit per
 * shift edge; rx_sr shifts in spi_miso on each sample edge. spi_mosi always
 * reflects tx_sr[7]; the byte path's DATA read and the FIFO path's RX push
 * both take rx_sr, which holds the complete byte from the last sample edge
 * onward (edge 14 for CPHA=0, edge 15 for CPHA=1) -- either way, already
 * final by the time DONE (or the push at the last edge) is reached.
 *
 * CPHA=1's first shift edge is edge 0 (is_shift_edge fires on even edges
 * when CPHA=1), but bit 7 was already placed by the preload above -- an
 * unconditional rotate there would shift it away before its own sample
 * edge (edge 1) ever reads it. `suppress_first_shift` skips just that one
 * edge; CPHA=0 never triggers it, since edge 0 there is a sample edge.
 */

module spi_master (
    input  wire        clk,
    input  wire        resetn,

    input  wire [3:0]  reg_div_we,   /* mem_wstrb when DIV is  selected+written, else 0 */
    input  wire [31:0] reg_div_di,
    output wire [31:0] reg_div_do,

    input  wire [3:0]  reg_ctrl_we,  /* mem_wstrb when CTRL is selected+written, else 0 */
    input  wire [31:0] reg_ctrl_di,
    output wire [31:0] reg_ctrl_do,

    input  wire         reg_data_we,  /* DATA selected && is_write */
    input  wire [31:0]  reg_data_di,
    input  wire         reg_data_re,  /* DATA selected && is_read; pops the RX FIFO */
    output wire [31:0]  reg_data_do,
    output wire         reg_data_wait,

    output wire [31:0]  reg_stat_do,  /* STATUS, read-only */

    /* Data requests for the DMA engine (rtl/dma.v). TX: the FIFO has room for a
     * whole TXW word, so a store of one never waits for the engine. RX: a whole
     * RXW word is queued, so a load of one never waits. Both are levels of the
     * FIFOs, so they only change when the FIFO's user or the shift engine moves
     * a byte -- while a DMA channel is the FIFO's one user, a request that was up
     * when a word started is still up when its access lands. */
    output wire         dreq_tx_room,
    output wire         dreq_rx_ready,

    input  wire [3:0]   reg_txw_we,   /* mem_wstrb when TXW is  selected+written, else 0 */
    input  wire [31:0]  reg_txw_di,
    output wire [31:0]  reg_txw_do,   /* reads 0; TXW is write-only */
    output wire         reg_txw_wait,

    input  wire [3:0]   reg_rxn_we,   /* mem_wstrb when RXN is  selected+written, else 0 */
    input  wire [31:0]  reg_rxn_di,
    output wire [31:0]  reg_rxn_do,   /* reads back the outstanding count */

    input  wire         reg_rxw_re,   /* RXW selected && is_read */
    output wire [31:0]  reg_rxw_do,
    output wire         reg_rxw_wait,

    output wire        spi_sck,
    output wire        spi_mosi,
    input  wire        spi_miso,
    output wire        spi_cs_n
);

    /* ---------------- DIV ---------------- */

    reg [31:0] div;

    always @(posedge clk) begin
        if (!resetn) begin
            div <= 32'h0;
        end else begin
            if (reg_div_we[0]) div[ 7: 0] <= reg_div_di[ 7: 0];
            if (reg_div_we[1]) div[15: 8] <= reg_div_di[15: 8];
            if (reg_div_we[2]) div[23:16] <= reg_div_di[23:16];
            if (reg_div_we[3]) div[31:24] <= reg_div_di[31:24];
        end
    end

    assign reg_div_do = div;

    /* ---------------- CTRL ----------------
     * Only byte 0 carries real bits; the other three wstrb lanes exist on
     * the bus but there is nothing above bit 2 to write, so only we[0] is
     * consulted -- a write that touches only bytes 1-3 (e.g. wstrb=4'b1110)
     * is legal and simply leaves CTRL unchanged, as for any lane of a
     * register that has nothing there to write.
     */
    reg [2:0] ctrl;
    localparam CPOL_BIT = 0, CPHA_BIT = 1, CS_BIT = 2;

    always @(posedge clk) begin
        if (!resetn)                ctrl <= 3'b000;
        else if (reg_ctrl_we[0])    ctrl <= reg_ctrl_di[2:0];
    end

    assign reg_ctrl_do = {29'b0, ctrl};
    assign spi_cs_n    = ~ctrl[CS_BIT];

    /* ---------------- FIFOs ----------------
     * Both are 32 x 8 LUT RAM (distributed), not BRAM: 32 bytes is 8 LUT6s
     * per FIFO, nothing next to the ~70-cycle path this block is on, and
     * the point of the FIFO is to let the CPU run ~2 bytes ahead of a wire
 *     that takes 16 clocks per byte, not to buffer whole blocks -- the
     * block lives in the DMA RAM / private RAM of the DMA design this
     * feeds (docs/dual-core-plan.md). A deeper FIFO would change nothing:
     * RXN-mode backpressure (the consumer's RXW reads pacing the engine)
     * and TXW's blocking-on-full are both already correct at any depth.
     *
     * Pointers are 5-bit and wrap mod 32; count = tail - head (mod 32),
     * empty when equal, full at 31 used. No nearly-full/nearly-empty
     * gray-coded anything: single clock domain, both sides here.
     */

    localparam integer FIFO_BITS = 5;   /* 32 bytes */
    localparam integer FIFO_DEPTH = (1 << FIFO_BITS);

    reg [7:0] tx_mem [0:FIFO_DEPTH-1];
    reg [FIFO_BITS-1:0] tx_head, tx_tail;
    wire [7:0] tx_out = tx_mem[tx_head];

    reg [7:0] rx_mem [0:FIFO_DEPTH-1];
    reg [FIFO_BITS-1:0] rx_head, rx_tail;
    wire [7:0] rx_out = rx_mem[rx_head];

    /* Used-byte counters, not derived (tail-head) counts. A difference in
     * mod-32 pointer arithmetic wraps back to a small number once the real
     * count passes 32, and a push gate keyed on that wrapped value happily
     * overwrites bytes the engine has not read yet -- observed in sim as a
     * CPU that queues faster than the engine drains silently losing every
     * byte past 32 (the wire stopped at exactly one FIFO worth of data)
     * and substituting lapped bytes for queued ones. Explicit counters
     * saturate at the real capacity, 0..32, and never wrap. Each counter
     * has exactly one always block, which sees every push and pop of its
     * FIFO, so there are no double drivers and no lost updates either. */
    reg [5:0] tx_used;
    reg [5:0] rx_used;

    /* ---------------- TXW: queue 4 bytes, one per cycle ----------------
     * txw_cnt counts the bytes already queued for the current reg_txw_we
     * assertion (0..4). The bus transaction cannot complete (reg_txw_wait)
     * until 4 are queued, and reg_txw_we is high for the whole stalled
     * transaction -- so the "reset when we drops" below is what keeps a
     * second TXW write (which always has a we-low gap, picorv32 deasserts
     * mem_valid synchronously after its one fire) from re-queuing the same
     * bytes: while we is high the counter only ever moves toward 4, and at
     * 4 the transaction fires. Same one-fire shape as the DATA engine
     * below, at register-write granularity. */
    reg [2:0] txw_cnt;   /* bytes queued for the current write, 0..4 */

    wire txw_push = reg_txw_we && (txw_cnt != 3'd4) && (tx_used != 6'd32);

    wire [7:0] txw_byte = (txw_cnt == 3'd0) ? reg_txw_di[ 7: 0] :
                          (txw_cnt == 3'd1) ? reg_txw_di[15: 8] :
                          (txw_cnt == 3'd2) ? reg_txw_di[23:16] :
                                              reg_txw_di[31:24];

    assign reg_txw_wait = reg_txw_we && (txw_cnt != 3'd4);
    assign reg_txw_do   = 32'b0;

    /* ---------------- RXW: pop 4 bytes, one per cycle ----------------
     * Same shape as TXW, mirrored for reads: rxw_cnt counts bytes popped
     * (0..4), reg_rxw_wait holds until 4 are off the FIFO, and the strobe
     * must drop between transactions for the counter to reset (a second
     * RXW read always has one). The accumulator shifts each popped byte in
     * at the TOP and moves the rest down (acc <= {rx_out, acc[31:8]}), so
     * after 4 pops the first byte has travelled to wdata[7:0] -- memory
     * order, matching TXW. (The opposite shift, acc <= {acc[23:0], rx_out},
     * is big-endian: it put the first byte in [31:24], disagreeing with this
     * comment and with the driver, which stores the low byte first -- every
     * word of an SD block would have come back byte-swapped.) An RXW issued with
     * fewer than 4 bytes queued simply waits for the engine to fill; an
     * RXW issued past the RXN count waits forever, by design (see the
     * register table above for why the 2-byte SD CRC goes through DATA). */
    reg  [2:0]  rxw_cnt;
    reg [31:0]  rxw_acc;

    wire rxw_pop = reg_rxw_re && (rxw_cnt != 3'd4) && (rx_used != 6'd0);

    assign reg_rxw_wait = reg_rxw_re && (rxw_cnt != 3'd4);
    assign reg_rxw_do   = rxw_acc;

    /* ---------------- transfer state machine ---------------- */

    localparam [1:0] IDLE = 2'd0, SHIFT = 2'd1, DONE = 2'd2;

    reg  [1:0]  state;
    reg  [7:0]  tx_sr;
    reg  [7:0]  rx_sr;
    reg  [3:0]  edge_cnt;   /* 0..15: two edges per bit, 8 bits */
    reg  [31:0] half_cnt;
    reg         sck_r;
    reg         cur_fifo;  /* this byte's response goes to the RX FIFO, not rx_sr */
    reg  [7:0]  stage_sr;  /* the next byte, waiting for its first shift edge (CPHA=1 reloads) */
    reg         pend_load; /* stage_sr is to be loaded into tx_sr at the next shift edge */

    wire start_data = reg_data_we && (state == IDLE);
    /* RXN backpressure. A byte's response is pushed into the RX FIFO at its
     * last edge, and a push into a full FIFO is dropped -- so an RXN byte may
     * only START when there will be room for its response, or the RXN count
     * would run down while the bytes it was meant to deliver are thrown away
     * and the consumer's RXW waits forever for bytes that no longer exist.
     * That is exactly what happened on the board the first time: the CPU
     * stalls now and then (a flash cache miss costs hundreds of clocks) while
     * the engine clocks a byte every 16, so a 32-byte FIFO overflows within a
     * 512-clock stall; an SD block read then hung at a different word on every
     * run, with the engine idle, RXN at 0 and one byte left queued.
     *
     *   idle start:      nothing is in flight, the response lands at the end
     *                    of this byte: room iff used < 32.
     *   seamless reload: the byte finishing NOW pushes first (+1), so the next
     *                    byte's push (>= 16 clocks later, pops can only help)
     *                    has room iff used + 1 < 32, i.e. used <= 30.
     *
     * Only RXN bytes wait. TXW bytes also push a response, but a transmit
     * burst has no consumer for it (the display never reads), so there the
     * push is simply dropped on a full FIFO and the wire never stalls. A
     * pending but blocked RXN also holds off the TX FIFO (start_fifo needs no
     * RXN pending) rather than let a TXW byte slip between the stream's bytes
     * -- the two paths are not mixed in one window anyway. */
    wire rxn_pending  = (rxn_cnt != 0);
    wire rx_room_idle = (rx_used != 6'd32);
    wire rx_room_seam = (rx_used <= 6'd30);

    wire start_rxn  = (state == IDLE) && !start_data && rxn_pending && rx_room_idle;
    wire start_fifo = (state == IDLE) && !start_data && !rxn_pending && (tx_used != 0);
    wire start_any  = start_data || start_rxn || start_fifo;

    /* The two TX FIFO pop events, seen by the tx_used counter: the IDLE
     * start above, and a seamless reload that pulls a FIFO byte (an RXN
     * reload pulls a dummy, nothing off the FIFO). The seamless leg MUST
     * carry tick: the seamless wire is true on every non-tick cycle once
     * edge_cnt sits at 15 (last_edge only means "at the boundary tick"),
     * and an ungated pop here would drain tx_used ~div times faster than
     * the FSM actually pops -- the counter then hits 0 while bytes are
     * still queued, next_fifo reads false, the chain stops after one
     * byte, and the stuck FIFO + an early busy-clear cascade from there
     * (observed at div=8 in sim; at div=0 the tick comes every cycle, so
     * the ungated wire happened to be right). */
    wire tx_pop = start_fifo || (tick && seamless && !next_rxn);

    assign reg_data_wait = reg_data_we && (state != DONE);

    wire tick             = (half_cnt == div);
    wire is_shift_edge    = (edge_cnt[0] != ctrl[CPHA_BIT]);
    wire is_sample_edge   = !is_shift_edge;
    wire last_edge        = (edge_cnt == 4'd15);

    /* CPHA=1's bit 7 is placed on MOSI by the preload at `start`, below --
     * exactly like CPHA=0's -- but CPHA=1's first *shift* edge is edge 0,
     * not edge 1 (is_shift_edge fires at even edges when CPHA=1). Rotating
     * tx_sr there too would shift bit 7 away before its own sample edge
     * (edge 1) ever reads it. Suppress just that one edge: the preload
     * already did its job, and the remaining 7 shift edges (2,4,...,14)
     * still correctly reveal bits 6 down to 0. CPHA=0 never hits this --
     * edge 0 there is a sample edge, never a shift edge. */
    wire suppress_first_shift = ctrl[CPHA_BIT] && (edge_cnt == 4'd0);

    /* At the last edge of a FIFO-sourced byte, the next byte (if one is
     * queued) loads straight into tx_sr and the state stays SHIFT: no DONE,
     * no IDLE, so the wire runs 16 clocks per byte with no gap. A pending
     * DATA write deliberately breaks the chain -- see "two paths" above.
     * A CPU-sourced byte always pays DONE, because reg_data_wait's
     * one-fire contract is defined on it. */
    wire next_rxn  = rxn_pending;
    wire next_fifo = (tx_used != 0);
    wire seamless  = last_edge && cur_fifo && !reg_data_we &&
                     ((next_rxn && rx_room_seam) || (!next_rxn && next_fifo));

    always @(posedge clk) begin
        if (!resetn) begin
            state    <= IDLE;
            tx_sr    <= 8'h00;
            rx_sr    <= 8'h00;
            edge_cnt <= 4'd0;
            half_cnt <= 32'd0;
            sck_r    <= 1'b0;
            cur_fifo <= 1'b0;
            stage_sr <= 8'h00;
            pend_load <= 1'b0;
            tx_head  <= {FIFO_BITS{1'b0}};
        end else begin
            case (state)
                IDLE: begin
                    if (start_any) begin
                        if (start_data) begin
                            tx_sr    <= reg_data_di[7:0];
                            cur_fifo <= 1'b0;
                        end else if (start_rxn) begin
                            tx_sr    <= 8'hFF;          /* SD/display receive dummy */
                            cur_fifo <= 1'b1;
                        end else begin
                            tx_sr    <= tx_out;
                            tx_head  <= tx_head + 1'b1; /* pop, byte above is read this cycle */
                            cur_fifo <= 1'b1;
                        end
                        sck_r    <= ctrl[CPOL_BIT];
                        edge_cnt <= 4'd0;
                        half_cnt <= 32'd0;
                        state    <= SHIFT;
                    end
                end

                SHIFT: begin
                    if (tick) begin
                        half_cnt <= 32'd0;
                        sck_r    <= ~sck_r;

                        /* The edge a staged byte is waiting for (CPHA=1 only, see
                         * the seamless reload below): its first bit goes out here,
                         * on a SHIFT edge, instead of the usual shift. */
                        if (pend_load) begin
                            tx_sr     <= stage_sr;
                            pend_load <= 1'b0;
                        end else if (is_shift_edge && !suppress_first_shift)
                            tx_sr <= {tx_sr[6:0], 1'b0};
                        if (is_sample_edge) rx_sr <= {rx_sr[6:0], spi_miso};

                        if (last_edge) begin
                            /* (A full FIFO-sourced byte's response is pushed
                             * to the RX FIFO by the rx block below, which
                             * sees this same cycle's last_edge/cur_fifo and
                             * corrects rx_sr for a CPHA=1 card's sample at
                             * this very edge.) */

                            if (seamless) begin
                                /* The next byte's first bit must not move MOSI on
                                 * the edge the far end latches this byte's LAST bit
                                 * on. In modes 0 and 2 (CPHA=0) the last edge is a
                                 * shift edge and the reload belongs on it, as here.
                                 * In modes 1 and 3 (CPHA=1) -- the display's -- the
                                 * last edge is the SAMPLING one: loading then
                                 * changes MOSI in the same clock as the edge, no
                                 * hold at all, a panel latches the new bit instead
                                 * of the old (seen as colour noise on the board,
                                 * and as 9992 mismatches in the SoC testbench when
                                 * it read MOSI on the edge). So the byte is staged
                                 * and goes out on the next edge, the leading one of
                                 * the new byte, half a period later -- exactly
                                 * where the byte-path start would have shifted it.
                                 * MOSI keeps the last bit until then. */
                                if (ctrl[CPHA_BIT]) begin
                                    stage_sr  <= next_rxn ? 8'hFF : tx_out;
                                    pend_load <= 1'b1;
                                end else begin
                                    tx_sr     <= next_rxn ? 8'hFF : tx_out;
                                end
                                if (!next_rxn)
                                    tx_head  <= tx_head + 1'b1;
                                cur_fifo <= 1'b1;
                                sck_r    <= ctrl[CPOL_BIT];
                                edge_cnt <= 4'd0;
                                half_cnt <= 32'd0;
                                /* state stays SHIFT */
                            end else begin
                                state <= DONE;
                            end
                        end else begin
                            edge_cnt <= edge_cnt + 1'b1;
                        end
                    end else begin
                        half_cnt <= half_cnt + 1'b1;
                    end
                end

                DONE: begin
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase

            /* An RXN=0 written while a byte is in flight (the SD driver's
             * error path does exactly that -- with its consumer dead the
             * engine parks on a full FIFO and busy never falls, so waiting
             * for idle is not an option) must not let that byte's response
             * push into the FIFO the same write just cleared: this kills
             * the in-flight byte's FIFO claim, its response lands in rx_sr
             * (the byte-path latch) instead, and the cleared FIFO stays
             * clean. Placed after the case so it also overrides a seamless
             * reload staged this same cycle. */
            if (rxn_we && (state == SHIFT))
                cur_fifo <= 1'b0;
        end
    end

    /* ---------------- STATUS ----------------
     * busy covers everything that could still put a byte on the wire or
     * take one off it: the engine mid-shift, TX FIFO undrained, RXN
     * outstanding. A driver uses it to decide "may I now change CS / start
     * the next window", never to pace a burst (RXW's own blocking paces
     * that). */
    wire busy = (state != IDLE) || (rxn_cnt != 0) || (tx_used != 0);

    /* [0] busy; [12:7] TX FIFO used bytes; [21:16] RX FIFO used bytes; the
     * rest read 0. The counts are 6-bit (0..32 of a 32-deep FIFO), placed
     * so the firmware's (STAT >> 16) & 0xFF read of the RX count still
     * works. */
    assign reg_stat_do = {10'b0, rx_used, 3'b0, tx_used, 6'b0, busy};

    assign dreq_tx_room  = (tx_used <= 6'd28);
    assign dreq_rx_ready = (rx_used >= 6'd4);

    /* ---------------- register writes/reads not owned by the FSM ---------------- */

    /* TXW queueing. tx_used only grows while this runs (the engine pops at
     * most one byte per 16 clocks), so a start with >=4 free never stalls
     * mid-word, and one with less just waits for room -- the CPU's store
     * completes either way, 4 bytes queued. The stall holds even at a full
     * FIFO (push paused, engine pops, push resumes), which is what keeps
     * the 4 bytes of one word from interleaving with another write's. */
    always @(posedge clk) begin
        if (!resetn) begin
            txw_cnt <= 3'd0;
            tx_tail <= {FIFO_BITS{1'b0}};
        end else begin
            if (!reg_txw_we)         txw_cnt <= 3'd0;
            else if (txw_push) begin
                tx_mem[tx_tail] <= txw_byte;
                tx_tail <= tx_tail + 1'b1;
                txw_cnt <= txw_cnt + 3'd1;
            end
        end
    end

    /* The TX FIFO's used-byte counter: one block, sees every push (txw
     * above) and every pop (the FSM's start_fifo and seamless reload).
     * Push and pop in the same cycle cancel, so the net is exact. */
    always @(posedge clk) begin
        if (!resetn)
            tx_used <= 6'd0;
        else
            tx_used <= tx_used + {5'b0, txw_push} - {5'b0, tx_pop};
    end

    /* RXN: latch a new count, and take the RX FIFO clear with it in the one
     * block below, so no byte from before this RXN can ever be read as this
     * stream's payload. Firmware writes RXN with the engine idle (between
     * the token poll and the first RXW of a block) -- with one sanctioned
     * exception, the abort path's RXN=0 while a byte is in flight (see the
     * cur_fifo reroute above). Because of that reroute the clear cannot
     * leak a stale byte either way, and the count cannot race a staged RXW
     * or an in-flight pop. */

    reg [15:0] rxn_cnt;

    assign reg_rxn_do = {16'b0, rxn_cnt};

    /* DATA read: pop one byte when the FIFO has one (the read strobe is
     * high for exactly the one cycle the transaction fires -- s_ready for
     * a DATA read is constant 1, so picorv32 completes it on the first
     * cycle and drops mem_valid synchronously); when the FIFO is empty,
     * fall back to rx_sr with no side effect, which is every legacy byte
     * path's case: its bytes never enter the FIFO (cur_fifo=0), so the
     * response to a DATA write is always read back through rx_sr. */
    /* Everything that moves the RX FIFO lives in this one block -- the
     * engine's push (a full FIFO-sourced byte), the RXN clear, the RXW
     * staging pop and the byte path's DATA-read pop -- so no pointer or
     * the used counter ever has two drivers, and same-cycle combinations
     * are settled arithmetically: both pops add their own bit to head and
     * subtract their own bit from used, which is the correct outcome even
     * in the driver-forbidden mixed case. */
    wire rxn_we      = reg_rxn_we[0];
    wire data_rd_pop = reg_data_re && (rx_used != 6'd0);
    wire rx_push_now = (state == SHIFT) && tick && last_edge && cur_fifo &&
                       (rx_used != 6'd32);

    always @(posedge clk) begin
        if (!resetn) begin
            rx_head <= {FIFO_BITS{1'b0}};
            rx_tail <= {FIFO_BITS{1'b0}};
            rx_used <= 6'd0;
        end else if (rxn_we) begin
            /* clear: nothing queued. The engine may be mid-byte when this
             * lands -- the SD driver's error path writes RXN=0 to kill a
             * stuck stream rather than wait for idle (impossible: with
             * its consumer dead, busy never falls) -- and the FSM block
             * above clears cur_fifo for exactly that case, so the in-flight
             * byte's response is rerouted to rx_sr and can never push into
             * the FIFO this write just emptied. */
            rx_head <= rx_tail;
            rx_used <= 6'd0;
        end else begin
            if (rx_push_now) begin
                /* rx_sr is final by now: at edge 15 a CPHA=1 card samples
                 * it right here, so the push takes this cycle's own sample
                 * into account rather than the one-cycle-old rx_sr a plain
                 * reference would read. */
                rx_mem[rx_tail] <= is_sample_edge ? {rx_sr[6:0], spi_miso} : rx_sr;
                rx_tail <= rx_tail + 1'b1;
            end
            rx_head <= rx_head + (rxw_pop ? 1'b1 : 1'b0) + (data_rd_pop ? 1'b1 : 1'b0);
            rx_used <= rx_used + {5'b0, rx_push_now}
                               - {5'b0, rxw_pop}
                               - {5'b0, data_rd_pop};
        end
    end

    /* rxw staging and rxn's whole state (latch and drain). rxn_cnt has one
     * block because the engine's RXN dummy bytes decrement it too (at an
     * IDLE start and a seamless reload): a second always block for the
     * RXN write would make it a multiply-driven net, which yosys rejects
     * outright ("net is multiply driven") and any tolerant tool would
     * resolve arbitrarily. A write overlapping a drain is the
     * driver-forbidden mixed case and the write wins here (firmware only
     * writes RXN with the engine idle anyway). */
    wire rxn_drain = start_rxn || (tick && seamless && next_rxn);

    always @(posedge clk) begin
        if (!resetn) begin
            rxn_cnt <= 16'd0;
        end else if (rxn_we) begin
            rxn_cnt <= reg_rxn_di[15:0];
        end else if (rxn_drain) begin
            rxn_cnt <= rxn_cnt - 16'd1;
        end
    end

    always @(posedge clk) begin
        if (!resetn) begin
            rxw_cnt <= 3'd0;
            rxw_acc <= 32'b0;
        end else begin
            if (!reg_rxw_re) begin
                rxw_cnt <= 3'd0;
            end else if (rxw_pop) begin
                rxw_acc <= {rx_out, rxw_acc[31:8]};
                rxw_cnt <= rxw_cnt + 3'd1;
            end
        end
    end

    assign reg_data_do = (rx_used != 6'd0) ? {24'b0, rx_out} : {24'b0, rx_sr};

    /* ---------------- pins ---------------- */

    assign spi_sck  = (state == SHIFT) ? sck_r : ctrl[CPOL_BIT];
    assign spi_mosi = (state == SHIFT || state == DONE) ? tx_sr[7] : 1'b0;

endmodule
