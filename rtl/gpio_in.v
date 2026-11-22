/* Debounced, edge-interruptible GPIO input block. Two of these are
 * instantiated in soc.v: one WIDTH=16 for the slide switches, one WIDTH=4
 * for the buttons. Register map and rationale: docs/peripherals.md, "Switches
 * and buttons".
 *
 * Pipeline per pin: 2-FF synchroniser -> sampled into `level` once every
 * SAMPLE_CYCLES clocks (the debounce period) -> an edge against the
 * previous sample, evaluated only on that same sampling cycle, sets a
 * sticky PEND bit if the pin's CFG says to watch that edge direction.
 *
 * Bus side is combinational and always ready, exactly like LED
 * (rtl/gpio_out.v) in soc.v: no wait states, no read side effects, a transfer sampled twice
 * (e.g. by a stalled caller) is harmless.
 */

module gpio_in #(
    parameter integer WIDTH         = 16,      /* 1..16: CFG holds 2 bits per pin */
    parameter integer SAMPLE_CYCLES = 500000   /* 10 ms at 50 MHz */
) (
    input  wire             clk,
    input  wire             resetn,
    input  wire [WIDTH-1:0] pins,     /* raw, asynchronous board inputs */
    input  wire             sel,      /* mem_valid && block address match */
    input  wire [3:0]       addr,     /* mem_addr[3:0] */
    input  wire [3:0]       wstrb,    /* mem_wstrb; nonzero = write */
    input  wire [31:0]      wdata,
    output reg  [31:0]      rdata,    /* combinational */
    output wire             irq
);

    localparam integer CFGW = 2 * WIDTH;
    /* $clog2(1) = 0, which would size samp_cnt to a 0-bit reg; clamp to 1
     * so degenerate SAMPLE_CYCLES values used in a testbench still work. */
    localparam integer CNTW = (SAMPLE_CYCLES <= 1) ? 1 : $clog2(SAMPLE_CYCLES);

    /* ---------------- synchroniser ----------------
     * Board inputs are fully asynchronous to clk; two flip-flops bring them
     * into this clock domain before anything downstream looks at them.
     */
    (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] sync_ff1;
    (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] sync_ff2;

    always @(posedge clk) begin
        if (!resetn) begin
            sync_ff1 <= {WIDTH{1'b0}};
            sync_ff2 <= {WIDTH{1'b0}};
        end else begin
            sync_ff1 <= pins;
            sync_ff2 <= sync_ff1;
        end
    end

    /* ---------------- sample strobe (debounce) ----------------
     * A free-running prescaler wraps every SAMPLE_CYCLES clocks. Only on
     * the wrap cycle is the synchronised input latched into `level`, and
     * only that cycle is checked for an edge -- any transition shorter
     * than one sample period (switch/button bounce) never produces a
     * separate `level` value, so it is filtered without a per-pin
     * debounce counter.
     */
    reg [CNTW-1:0] samp_cnt;
    wire strobe = (samp_cnt == SAMPLE_CYCLES - 1);

    always @(posedge clk) begin
        if (!resetn)     samp_cnt <= {CNTW{1'b0}};
        else if (strobe) samp_cnt <= {CNTW{1'b0}};
        else              samp_cnt <= samp_cnt + 1'b1;
    end

    /* ---------------- debounced level + edge detect ----------------
     * `level` is the accepted (debounced) sample -> the DATA register.
     *
     * The edge compares the *incoming* sample (sync_ff2, about to become
     * the new `level`) against the *current* `level`, so PEND is set on
     * the very strobe cycle `level` changes -- no separate previous-sample
     * register is needed.
     */
    reg [WIDTH-1:0] level;

    wire [WIDTH-1:0] rise = strobe ? (sync_ff2 & ~level) : {WIDTH{1'b0}};
    wire [WIDTH-1:0] fall = strobe ? (~sync_ff2 & level) : {WIDTH{1'b0}};

    always @(posedge clk) begin
        if (!resetn)     level <= {WIDTH{1'b0}};
        else if (strobe) level <= sync_ff2;
    end

    /* ---------------- bus decode ----------------
     * addr[3:2] picks the word: 00 DATA, 01 CFG, 10 PEND, 11 unused (0xC).
     */
    localparam [1:0] SEL_DATA = 2'b00,
                      SEL_CFG  = 2'b01,
                      SEL_PEND = 2'b10;

    wire [1:0] reg_sel  = addr[3:2];
    wire       is_write = |wstrb;

    wire cfg_write  = sel && is_write && (reg_sel == SEL_CFG);
    wire pend_write = sel && is_write && (reg_sel == SEL_PEND);

    /* Per-byte write enable, replicated to bit granularity. Shared by the
     * CFG and PEND writers; bits at or above CFGW/WIDTH are simply never
     * reached by their respective loops below. */
    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};

    /* ---------------- CFG ----------------
     * 2 bits per pin: CFG[2n] = rising enable, CFG[2n+1] = falling enable.
     * Sized to exactly CFGW = 2*WIDTH bits, so bits at or above CFGW don't
     * exist in the register: writes there are unreachable and reads return
     * 0 from the zero-initialised rdata mux below.
     */
    reg [CFGW-1:0] cfg;
    integer k;

    /* The value CFG has after this cycle's write, if one is landing. `hit`
     * below must be evaluated against THIS, not the stale register: a CFG
     * write granted on a strobe cycle that has an edge would otherwise
     * consume the edge under the old configuration -- the level register
     * still advances, so an event the write was enabling is lost. */
    wire [CFGW-1:0] cfg_next = cfg_write
        ? ((cfg & ~byte_mask[CFGW-1:0]) | (wdata & byte_mask[CFGW-1:0]))
        : cfg;

    always @(posedge clk) begin
        if (!resetn) begin
            cfg <= {CFGW{1'b0}};
        end else if (cfg_write) begin
            for (k = 0; k < CFGW; k = k + 1)
                if (byte_mask[k]) cfg[k] <= wdata[k];
        end
    end

    wire [WIDTH-1:0] cfg_rise;
    wire [WIDTH-1:0] cfg_fall;

    genvar gi;
    generate
        for (gi = 0; gi < WIDTH; gi = gi + 1) begin : cfg_split
            assign cfg_rise[gi] = cfg_next[2*gi];
            assign cfg_fall[gi] = cfg_next[2*gi + 1];
        end
    endgenerate

    wire [WIDTH-1:0] hit = (rise & cfg_rise) | (fall & cfg_fall);

    /* ---------------- PEND (RW1C) ----------------
     * Set-wins-over-clear: `hit` is ORed in *after* the write-1-to-clear
     * mask is applied to the same register update, so an edge landing the
     * same cycle as a clear of that bit leaves the bit set -- no event is
     * lost.
     */
    reg [WIDTH-1:0] pend;
    wire [WIDTH-1:0] w1c_mask = pend_write ? (wdata[WIDTH-1:0] & byte_mask[WIDTH-1:0])
                                            : {WIDTH{1'b0}};

    always @(posedge clk) begin
        if (!resetn) pend <= {WIDTH{1'b0}};
        else         pend <= (pend & ~w1c_mask) | hit;
    end

    assign irq = |pend;

    /* ---------------- reads (combinational, always ready) ---------------- */
    always @* begin
        rdata = 32'h0000_0000;
        case (reg_sel)
            SEL_DATA: rdata[WIDTH-1:0] = level;
            SEL_CFG:  rdata[CFGW-1:0] = cfg;
            SEL_PEND: rdata[WIDTH-1:0] = pend;
            default:  ; /* 0xC and anything else reads 0 */
        endcase
    end

endmodule
