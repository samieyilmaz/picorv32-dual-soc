/* General-purpose I/O block: WIDTH pins, each of which can be an input or an
 * output, with atomic bit operations, an optional debounce on the input side
 * and per-pin edge interrupts. One block for everything that is a plain pin on
 * this board -- the LEDs, the switches, the buttons and the display's DC/RST
 * pins -- instead of an output-only and an input-only block.
 * Register map and rationale: docs/peripherals.md, "GPIO".
 *
 * The block never touches a pad. It exposes three vectors per pin and the
 * board top level (board/basys3/top.v) decides what a pad is:
 *
 *   pins_o   the output latch                       (what to drive)
 *   pins_oe  1 = the pin drives pins_o              (tri-state control)
 *   pins_i   the pad's level                        (what to sample)
 *
 * A bidirectional pad is `assign pad = oe ? o : 1'bz` with i = pad; a pad that
 * is output-only on the board (an LED) ignores oe, and its pins_i is wired to
 * pins_o, so IN reads back what is driven; an input-only pad (a switch) leaves
 * pins_o and pins_oe unconnected.
 *
 * Registers (word index in addr[5:2], i.e. byte offsets in a 64 B window):
 *
 *   +0x00  OUT       RW   the output latch; a write replaces the bits its byte lanes carry
 *   +0x04  OUT_SET   WO   OUT |=  wdata   (reads return OUT)
 *   +0x08  OUT_CLR   WO   OUT &= ~wdata   (reads return OUT)
 *   +0x0C  OUT_XOR   WO   OUT ^=  wdata   (reads return OUT)
 *   +0x10  IN        RO   the pins: synchronised, and debounced if DEBOUNCE_CYCLES > 0
 *   +0x14  DIR       RW   1 = output; bits outside OE_MASK read 0 and ignore writes
 *   +0x18  DIR_SET   WO   DIR |=  wdata   (reads return DIR)
 *   +0x1C  DIR_CLR   WO   DIR &= ~wdata   (reads return DIR)
 *   +0x20  IRQ_RISE  RW   1 = a rising edge on this pin sets its PEND bit
 *   +0x24  IRQ_FALL  RW   1 = a falling edge on this pin sets its PEND bit
 *   +0x28  IRQ_PEND  RW1C sticky edge flags; irq = |IRQ_PEND
 *
 * The OUT group keeps the layout of the output-only block before it, so code that wrote the
 * LED register keeps working. Why the aliases (SET/CLR/XOR, DIR_SET/CLR): a
 * plain register changes one bit by read-modify-write -- three bus
 * transactions, and if the other core changes a different bit of the same
 * block in between, one of the two changes is lost. The aliases do the modify
 * in hardware, in the one cycle the bus write is served; two cores changing
 * different bits never undo each other (the two writes are served one after
 * the other by the block's rtl/bus/arb2.v, each applied to the register as it is
 * then). Per-byte wstrb applies to every write the same way: only the lanes it
 * enables take part.
 *
 * Direction is checked in hardware: OE_MASK names the pins that can ever drive
 * (all of them for an LED, none for a switch), and DIR cannot set any other
 * bit. A pad that is input-only on the board therefore cannot be turned into
 * an output by a stray write. DIR_RESET is the direction after reset; for a
 * bidirectional bank it is 0 (every pin an input, high impedance), the safe
 * default.
 *
 * Input path per pin: 2-FF synchroniser -> sampled into `level` once every
 * DEBOUNCE_CYCLES clocks (every clock when it is 0 or 1) -> an edge of the
 * incoming sample against the current `level`, evaluated only on that same
 * sampling cycle, sets a sticky PEND bit if IRQ_RISE/IRQ_FALL say to watch
 * that direction. A transition shorter than one sample period never produces
 * a separate `level` value, so bounce is filtered without a per-pin counter.
 *
 * Bus side is combinational and always ready: no wait states, no read side
 * effects, a transfer sampled twice (e.g. by a stalled caller) is harmless.
 */

module gpio #(
    parameter integer WIDTH           = 16,           /* 1..32 */
    parameter [31:0]  OE_MASK         = 32'hFFFF_FFFF, /* pins that can ever drive */
    parameter [31:0]  DIR_RESET       = 32'h0000_0000, /* direction after reset, 1 = output */
    parameter integer DEBOUNCE_CYCLES = 0              /* 0/1: none; N: sample every N clocks */
) (
    input  wire              clk,
    input  wire              resetn,

    input  wire              sel,      /* mem_valid && block address match */
    input  wire [5:0]        addr,     /* mem_addr[5:0]; the register is addr[5:2] */
    input  wire [3:0]        wstrb,    /* mem_wstrb; nonzero = write */
    input  wire [31:0]       wdata,
    output reg  [31:0]       rdata,    /* combinational */

    output wire [WIDTH-1:0]  pins_o,
    output wire [WIDTH-1:0]  pins_oe,
    input  wire [WIDTH-1:0]  pins_i,   /* raw, asynchronous pad levels */
    output wire              irq
);

    /* $clog2(1) = 0, which would size samp_cnt to a 0-bit reg; clamp to 1 so
     * degenerate values used in a testbench still work. */
    localparam integer CNTW = (DEBOUNCE_CYCLES <= 1) ? 1 : $clog2(DEBOUNCE_CYCLES);

    localparam [3:0] R_OUT = 4'd0, R_SET = 4'd1, R_CLR = 4'd2, R_XOR = 4'd3,
                     R_IN  = 4'd4, R_DIR = 4'd5, R_DSET = 4'd6, R_DCLR = 4'd7,
                     R_RISE = 4'd8, R_FALL = 4'd9, R_PEND = 4'd10;

    wire [3:0] reg_sel  = addr[5:2];
    wire       is_write = sel && |wstrb;

    /* Per-byte write enable, replicated to bit granularity. */
    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};

    /* ---------------- output latch and direction ---------------- */
    reg [WIDTH-1:0] out_reg;
    reg [WIDTH-1:0] dir_reg;
    integer k;

    wire [WIDTH-1:0] oe_mask = OE_MASK[WIDTH-1:0];

    always @(posedge clk) begin
        if (!resetn) begin
            out_reg <= {WIDTH{1'b0}};
            dir_reg <= DIR_RESET[WIDTH-1:0] & oe_mask;
        end else if (is_write) begin
            for (k = 0; k < WIDTH; k = k + 1)
                if (byte_mask[k])
                    case (reg_sel)
                        R_OUT:  out_reg[k] <= wdata[k];
                        R_SET:  out_reg[k] <= out_reg[k] | wdata[k];
                        R_CLR:  out_reg[k] <= out_reg[k] & ~wdata[k];
                        R_XOR:  out_reg[k] <= out_reg[k] ^ wdata[k];
                        R_DIR:  dir_reg[k] <= wdata[k] & oe_mask[k];
                        R_DSET: dir_reg[k] <= (dir_reg[k] | wdata[k]) & oe_mask[k];
                        R_DCLR: dir_reg[k] <= dir_reg[k] & ~wdata[k];
                        default: ;
                    endcase
        end
    end

    assign pins_o  = out_reg;
    assign pins_oe = dir_reg;

    /* ---------------- synchroniser ----------------
     * Pad levels are fully asynchronous to clk; two flip-flops bring them into
     * this clock domain before anything downstream looks at them.
     */
    (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] sync_ff1;
    (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] sync_ff2;

    always @(posedge clk) begin
        if (!resetn) begin
            sync_ff1 <= {WIDTH{1'b0}};
            sync_ff2 <= {WIDTH{1'b0}};
        end else begin
            sync_ff1 <= pins_i;
            sync_ff2 <= sync_ff1;
        end
    end

    /* ---------------- sample strobe (debounce) ----------------
     * With DEBOUNCE_CYCLES <= 1 every clock is a sampling cycle and `level` is
     * the synchronised pin. Otherwise a free-running prescaler wraps every
     * DEBOUNCE_CYCLES clocks and only the wrap cycle latches `level`.
     */
    wire strobe;
    generate
        if (DEBOUNCE_CYCLES <= 1) begin : nodeb
            assign strobe = 1'b1;
        end else begin : deb
            reg [CNTW-1:0] samp_cnt;
            assign strobe = (samp_cnt == DEBOUNCE_CYCLES - 1);
            always @(posedge clk) begin
                if (!resetn)     samp_cnt <= {CNTW{1'b0}};
                else if (strobe) samp_cnt <= {CNTW{1'b0}};
                else             samp_cnt <= samp_cnt + 1'b1;
            end
        end
    endgenerate

    /* `level` is the accepted sample -> IN. The edge compares the *incoming*
     * sample (sync_ff2, about to become the new `level`) against the current
     * `level`, so PEND is set on the very cycle `level` changes -- no separate
     * previous-sample register is needed. */
    reg [WIDTH-1:0] level;

    wire [WIDTH-1:0] rise = strobe ? (sync_ff2 & ~level) : {WIDTH{1'b0}};
    wire [WIDTH-1:0] fall = strobe ? (~sync_ff2 & level) : {WIDTH{1'b0}};

    always @(posedge clk) begin
        if (!resetn)     level <= {WIDTH{1'b0}};
        else if (strobe) level <= sync_ff2;
    end

    /* ---------------- edge enables ---------------- */
    reg [WIDTH-1:0] irq_rise;
    reg [WIDTH-1:0] irq_fall;

    wire rise_write = is_write && (reg_sel == R_RISE);
    wire fall_write = is_write && (reg_sel == R_FALL);

    /* The value an enable register has after this cycle's write, if one is
     * landing. `hit` below must be evaluated against THIS, not the stale
     * register: an enable write granted on a sampling cycle that has an edge
     * would otherwise consume the edge under the old configuration -- `level`
     * still advances, so an event the write was enabling is lost. */
    wire [WIDTH-1:0] rise_next = rise_write
        ? ((irq_rise & ~byte_mask[WIDTH-1:0]) | (wdata[WIDTH-1:0] & byte_mask[WIDTH-1:0]))
        : irq_rise;
    wire [WIDTH-1:0] fall_next = fall_write
        ? ((irq_fall & ~byte_mask[WIDTH-1:0]) | (wdata[WIDTH-1:0] & byte_mask[WIDTH-1:0]))
        : irq_fall;

    always @(posedge clk) begin
        if (!resetn) begin
            irq_rise <= {WIDTH{1'b0}};
            irq_fall <= {WIDTH{1'b0}};
        end else begin
            irq_rise <= rise_next;
            irq_fall <= fall_next;
        end
    end

    wire [WIDTH-1:0] hit = (rise & rise_next) | (fall & fall_next);

    /* ---------------- PEND (RW1C) ----------------
     * Set-wins-over-clear: `hit` is ORed in *after* the write-1-to-clear mask
     * is applied to the same register update, so an edge landing the same
     * cycle as a clear of that bit leaves the bit set -- no event is lost.
     */
    reg  [WIDTH-1:0] pend;
    wire [WIDTH-1:0] w1c_mask = (is_write && reg_sel == R_PEND)
                                ? (wdata[WIDTH-1:0] & byte_mask[WIDTH-1:0])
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
            R_OUT, R_SET, R_CLR, R_XOR: rdata[WIDTH-1:0] = out_reg;
            R_IN:                       rdata[WIDTH-1:0] = level;
            R_DIR, R_DSET, R_DCLR:      rdata[WIDTH-1:0] = dir_reg;
            R_RISE:                     rdata[WIDTH-1:0] = irq_rise;
            R_FALL:                     rdata[WIDTH-1:0] = irq_fall;
            R_PEND:                     rdata[WIDTH-1:0] = pend;
            default: ;   /* the rest of the window reads 0 */
        endcase
    end

endmodule
