/* General-purpose DMA engine: four channels sharing one bus-master port. It
 * moves 32-bit words from a source address to a destination address, paced by
 * an optional data request (DREQ) from a peripheral, and knows nothing about
 * which peripheral that is -- the display SPI's FIFO is one user, not the
 * purpose. Design and the reasons for it: docs/dma-design.md.
 *
 * Registers (one 256-byte window, word accesses only -- a write that does not
 * have all four byte strobes set is ignored; a read returns the whole word).
 * Channel n (0..3) at offset 0x20*n:
 *
 *   +0x00 SRC     RW  source address (word aligned)
 *   +0x04 DST     RW  destination address (word aligned)
 *   +0x08 CNT     RW  words to move; while the channel runs it reads the words
 *                     still to go. 0 is a transfer of nothing: START completes
 *                     it at once.
 *   +0x0C CTRL    RW  bit0  START   (write 1: begin; reads 0)
 *                     bit1  SRC_INC (source address += 4 after each word)
 *                     bit2  DST_INC
 *                     bits[5:3] TREQ_SEL: 0 = no pacing (memory to memory),
 *                         1 JA SPI TX has room for a word, 2 JA SPI RX holds
 *                         a word, 3 SPI1 TX has room, 4 SPI1 RX holds a word;
 *                         5..7 reserved, the channel never gets ready
 *                     bit6  IRQ_EN  raise IRQ 8 (to the owner core) on finish
 *                     bit7  CHAIN_EN start channel CHAIN_TO when this one
 *                           finishes without error
 *                     bits[9:8] CHAIN_TO
 *                     bit11 ABORT   (write 1 while running: stop at the next
 *                           word boundary, STATUS.ERR; reads 0)
 *                     The configuration (everything but START/ABORT) and
 *                     SRC/DST/CNT can only be written while the channel is
 *                     idle; a write to a running channel changes nothing,
 *                     except ABORT.
 *   +0x10 STATUS  RO  bit0 BUSY, bit1 DONE (finished all words), bit2 ERR
 *                     (refused access or aborted), bit8 OWNER (the core that
 *                     started it). DONE and ERR stay until the next START.
 *
 * Global:
 *   +0x80 INTR    RW1C bit n: channel n finished with IRQ_EN set (DONE or ERR
 *                     in its STATUS says which). Write 1 to clear.
 *   +0x84 ACTIVE  RO  bit n: channel n is running.
 *
 * What a transfer is. One word is a READ on the bus (source address), a pause
 * of one clock, a WRITE (destination address) of what the read returned, and a
 * pause of one clock. The pauses matter: the SPI block's TXW/RXW registers
 * count the bytes of one access and reset when their strobe drops, so two
 * accesses to one must not run together. A DREQ is looked at once, when a word
 * starts: the SPI blocks raise TX-room only when the FIFO has room for a whole
 * word and RX-ready only when a whole word is waiting, and nothing else may
 * use that FIFO while a channel does (the channel is the FIFO's one user for
 * the transfer), so what was true at the start is still true when the access
 * lands and the bus is never stalled waiting for the peripheral.
 *
 * Channels take turns, one word each, round robin among those that are running
 * and ready. A channel that finishes with CHAIN_EN starts the channel named by
 * CHAIN_TO (with the finishing channel's owner, and the target's own
 * registers); a target that is still running is not restarted.
 *
 * Authority. A channel acts for the core that started it (OWNER). The SoC
 * checks every access the engine makes against that core's peripheral ownership
 * (rtl/soc/soc.v) and answers a refused one with m_refused instead of performing
 * it: the channel stops with ERR, nothing reaches the peripheral, and no
 * BUSFAULT is raised on either core. When core 1 is held in reset (core1_run
 * 0) the channels it owns are aborted, at a word boundary like ABORT -- a stop
 * never cuts an access in half.
 */

module dma (
    input  wire        clk,
    input  wire        resetn,

    /* register slave: always ready in the cycle it is selected */
    input  wire        reg_valid,
    input  wire [7:0]  reg_addr,       /* byte offset in the window */
    input  wire [31:0] reg_wdata,
    input  wire [3:0]  reg_wstrb,
    input  wire        reg_master,     /* the core making the access */
    output reg  [31:0] reg_rdata,

    /* the engine's bus-master port */
    output wire        m_valid,
    output wire [31:0] m_addr,
    output wire [31:0] m_wdata,
    output wire [3:0]  m_wstrb,
    output wire        m_owner,        /* the core this access acts for */
    input  wire        m_ready,
    input  wire        m_refused,      /* with m_ready: the access was refused, not performed */
    input  wire [31:0] m_rdata,

    /* data requests, TREQ_SEL 1..4 */
    input  wire [3:0]  dreq,           /* {SPI1 RX, SPI1 TX, JA RX, JA TX} */

    input  wire        core1_run,
    output wire [1:0]  irq             /* per tile: a pending finish of a channel it owns */
);

    localparam integer NCH = 4;

    /* ---------------- per-channel state ---------------- */

    reg [31:0] src    [0:NCH-1];
    reg [31:0] dst    [0:NCH-1];
    reg [31:0] cnt    [0:NCH-1];
    reg [NCH-1:0] src_inc, dst_inc, irq_en, chain_en;
    reg [2:0]  treq   [0:NCH-1];
    reg [1:0]  chain_to [0:NCH-1];
    reg [NCH-1:0] busy, done, err, owner, intr, abort_p;

    /* ---------------- engine state ---------------- */

    localparam [2:0] S_IDLE = 3'd0, S_RD = 3'd1, S_GAP1 = 3'd2, S_WR = 3'd3, S_GAP2 = 3'd4;

    reg [2:0]  st;
    reg [1:0]  cur;          /* the channel being served */
    reg [1:0]  rr;           /* the channel served last */
    reg [31:0] latch;        /* the word read, to be written */
    reg [31:0] acc_addr;     /* the address of the access in progress, and ... */
    reg        acc_owner;    /* ... the core it acts for: registers, see below */

    /* ---------------- register writes decoded ---------------- */

    wire        wr   = reg_valid && (reg_wstrb == 4'hF);
    wire        chsel = !reg_addr[7];
    wire [1:0]  wch  = reg_addr[6:5];
    wire [2:0]  wreg = reg_addr[4:2];

    wire        start_wr = wr && chsel && (wreg == 3'd3) && reg_wdata[0];

    /* ---------------- which channels may take a turn ---------------- */

    wire [NCH-1:0] abort_eff;
    wire [NCH-1:0] dreq_ok;
    wire [NCH-1:0] want;

    genvar g;
    generate
        for (g = 0; g < NCH; g = g + 1) begin : chan
            assign abort_eff[g] = abort_p[g] || (owner[g] && !core1_run);
            assign dreq_ok[g]   = (treq[g] == 3'd0) ? 1'b1 :
                                  (treq[g] <= 3'd4) ? dreq[treq[g] - 3'd1] : 1'b0;
            assign want[g]      = busy[g] && !abort_eff[g] && (cnt[g] != 32'd0) && dreq_ok[g];
        end
    endgenerate

    /* round robin: the first ready channel after the one served last --
     * pj = rr + pi wraps modulo 4 by simply overflowing the 2-bit register,
     * so the scan starts at rr+1 and the loop ends at rr+4 == rr. */
    reg        found;
    reg [1:0]  pick;
    integer    pi;
    reg [1:0]  pj;
    always @* begin
        found = 1'b0;
        pick  = 2'd0;
        for (pi = 1; pi <= NCH; pi = pi + 1) begin
            pj = rr + pi[1:0];
            if (!found && want[pj]) begin
                found = 1'b1;
                pick  = pj;
            end
        end
    end

    /* ---------------- bus port ---------------- */

    /* The access's address and owner are registers, loaded as the access is
     * set up (the source's when a channel is picked, the destination's when its
     * read is done), not a mux of the four channels' registers by `cur`. This is
     * the engine's half of the path every access takes: address, then the SoC's
     * decode and ownership check, then the arbiter's grant, then the slave's
     * ready back. With the mux in front it was the longest path in the design
     * (Fmax fell to 51.8 MHz against a 50 MHz clock); from a flip-flop it is
     * shorter by the mux, and nothing else changes -- the address is stable for
     * the whole access either way. */
    assign m_valid = (st == S_RD) || (st == S_WR);
    assign m_addr  = acc_addr;
    assign m_wdata = latch;
    assign m_wstrb = (st == S_WR) ? 4'hF : 4'h0;
    assign m_owner = acc_owner;

    wire ev_word = (st == S_WR) && m_ready && !m_refused;
    wire ev_err  = ((st == S_RD) || (st == S_WR)) && m_ready && m_refused;
    wire fin_ok  = ev_word && (cnt[cur] == 32'd1);

    /* ---------------- chain and start requests ---------------- */

    wire [1:0]     tgt          = chain_to[cur];
    wire           chain_fire   = fin_ok && chain_en[cur] && (tgt != cur) && !busy[tgt];

    reg  [NCH-1:0] start_req;           /* channels that start this clock */
    reg  [NCH-1:0] start_own;           /* ... for which core */
    integer        si;
    always @* begin
        start_req = {NCH{1'b0}};
        start_own = {NCH{1'b0}};
        for (si = 0; si < NCH; si = si + 1) begin
            if (start_wr && wch == si && !busy[si]) begin
                start_req[si] = 1'b1;
                start_own[si] = reg_master;
            end
            if (chain_fire && tgt == si) begin
                start_req[si] = 1'b1;
                start_own[si] = owner[cur];
            end
        end
    end

    /* ---------------- the sequential block ---------------- */

    integer n;
    reg     irq_new;

    always @(posedge clk) begin
        if (!resetn) begin
            st <= S_IDLE; cur <= 2'd0; rr <= 2'd0; latch <= 32'b0;
            acc_addr <= 32'b0; acc_owner <= 1'b0;
            src_inc <= 0; dst_inc <= 0; irq_en <= 0; chain_en <= 0;
            busy <= 0; done <= 0; err <= 0; owner <= 0; intr <= 0; abort_p <= 0;
            for (n = 0; n < NCH; n = n + 1) begin
                src[n] <= 32'b0; dst[n] <= 32'b0; cnt[n] <= 32'b0;
                treq[n] <= 3'd0; chain_to[n] <= 2'd0;
            end
        end else begin
            /* ---- register writes (lowest priority) ---- */
            if (wr && chsel && !busy[wch]) begin
                case (wreg)
                    3'd0: src[wch] <= reg_wdata;
                    3'd1: dst[wch] <= reg_wdata;
                    3'd2: cnt[wch] <= reg_wdata;
                    3'd3: begin
                        src_inc[wch]  <= reg_wdata[1];
                        dst_inc[wch]  <= reg_wdata[2];
                        treq[wch]     <= reg_wdata[5:3];
                        irq_en[wch]   <= reg_wdata[6];
                        chain_en[wch] <= reg_wdata[7];
                        chain_to[wch] <= reg_wdata[9:8];
                    end
                    default: ;
                endcase
            end
            if (wr && chsel && (wreg == 3'd3) && reg_wdata[11] && busy[wch])
                abort_p[wch] <= 1'b1;
            if (wr && !chsel && (reg_addr[6:2] == 5'd0))
                intr <= intr & ~reg_wdata[NCH-1:0];

            /* ---- the engine ---- */
            case (st)
                S_IDLE: if (found) begin
                    cur       <= pick;
                    acc_addr  <= src[pick];
                    acc_owner <= owner[pick];
                    st        <= S_RD;
                end
                S_RD: if (m_ready) begin
                    if (m_refused) st <= S_IDLE;           /* ev_err below */
                    else begin
                        latch    <= m_rdata;
                        acc_addr <= dst[cur];
                        st       <= S_GAP1;
                    end
                end
                S_GAP1: st <= S_WR;
                S_WR: if (m_ready) begin
                    st <= m_refused ? S_IDLE : S_GAP2;
                    rr <= cur;
                end
                S_GAP2: st <= S_IDLE;
                default: st <= S_IDLE;
            endcase

            if (ev_word) begin
                if (src_inc[cur]) src[cur] <= src[cur] + 32'd4;
                if (dst_inc[cur]) dst[cur] <= dst[cur] + 32'd4;
                cnt[cur] <= cnt[cur] - 32'd1;
                if (fin_ok) begin
                    busy[cur] <= 1'b0;
                    done[cur] <= 1'b1;
                    if (irq_en[cur]) intr[cur] <= 1'b1;
                end
            end
            if (ev_err) begin
                busy[cur] <= 1'b0;
                err[cur]  <= 1'b1;
                if (irq_en[cur]) intr[cur] <= 1'b1;
            end

            /* ---- abort: only at a word boundary, never mid-access ---- */
            for (n = 0; n < NCH; n = n + 1) begin
                if (busy[n] && abort_eff[n] && !(st != S_IDLE && cur == n)) begin
                    busy[n]    <= 1'b0;
                    err[n]     <= 1'b1;
                    abort_p[n] <= 1'b0;
                    if (irq_en[n]) intr[n] <= 1'b1;
                end
            end

            /* ---- start (highest priority: it clears what the last run left) ---- */
            for (n = 0; n < NCH; n = n + 1) begin
                if (start_req[n]) begin
                    irq_new = (start_wr && wch == n) ? reg_wdata[6] : irq_en[n];
                    owner[n]   <= start_own[n];
                    err[n]     <= 1'b0;
                    abort_p[n] <= 1'b0;
                    if (cnt[n] == 32'd0) begin
                        busy[n] <= 1'b0;
                        done[n] <= 1'b1;
                        if (irq_new) intr[n] <= 1'b1;
                    end else begin
                        busy[n] <= 1'b1;
                        done[n] <= 1'b0;
                    end
                end
            end
        end
    end

    /* ---------------- register reads ---------------- */

    always @* begin
        reg_rdata = 32'b0;
        if (chsel) begin
            case (wreg)
                3'd0: reg_rdata = src[wch];
                3'd1: reg_rdata = dst[wch];
                3'd2: reg_rdata = cnt[wch];
                3'd3: reg_rdata = {22'b0, chain_to[wch], chain_en[wch], irq_en[wch],
                                   treq[wch], dst_inc[wch], src_inc[wch], 1'b0};
                3'd4: reg_rdata = {23'b0, owner[wch], 5'b0, err[wch], done[wch], busy[wch]};
                default: ;
            endcase
        end else begin
            case (reg_addr[6:2])
                5'd0: reg_rdata = {{(32-NCH){1'b0}}, intr};
                5'd1: reg_rdata = {{(32-NCH){1'b0}}, busy};
                default: ;
            endcase
        end
    end

    /* A finished channel interrupts the core that started it. */
    assign irq = {|(intr & owner), |(intr & ~owner)};

endmodule
