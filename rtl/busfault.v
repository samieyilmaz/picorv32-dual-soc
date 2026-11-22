/* Bus-fault recorder. Instantiated once per tile, in rtl/tile.v, sitting off
 * to the side of that tile's `ext_unmapped`: every access the uncore decode
 * does not recognise -- or refuses under IPC's ACCESS mask -- still gets
 * acked (tile.v drives ext_unmapped and carries on), but now it also strobes
 * this block, which latches the first one and raises an interrupt (IRQ 5).
 * Register map and rationale: docs/peripherals.md, "Bus fault recorder".
 *
 * First-fault-wins: the address with diagnostic value is the FIRST stray
 * access, not whatever happened to arrive last, so a second fault that lands
 * while PEND[0] is still set only bumps the PEND[1] overflow bit and leaves
 * ADDR/INFO untouched.
 *
 * `fault` is a bus-timing contract, not something this module verifies
 * itself: the caller (each tile's rtl/tile.v) must present it high for
 * exactly one clock per faulting transaction. tile.v does this by
 * qualifying its strobe with the tile's own `mem_ready`
 * (fault_strobe = unmapped_sel && mem_ready) rather than the raw decode --
 * see the comment there for why that is exactly one cycle.
 * Given that contract, the logic below needs no debounce of its own, same as
 * gpio_in.v needs none on `sel`.
 *
 * Bus side is combinational and always ready, exactly like gpio_in.v: no
 * wait states, no read side effects, a transfer sampled twice is harmless.
 */

module busfault (
    input  wire        clk,
    input  wire        resetn,

    /* The faulting transaction, valid while `fault` is high. */
    input  wire        fault,           /* one-cycle strobe: an access retired against no decoded peripheral */
    input  wire [31:0] fault_addr,      /* mem_addr of that access */
    input  wire        fault_is_write,  /* mem_wstrb != 0 for that access */
    input  wire        fault_is_instr,  /* mem_instr for that access */

    input  wire        sel,      /* mem_valid && block address match */
    input  wire [3:0]  addr,     /* mem_addr[3:0] */
    input  wire [3:0]  wstrb,    /* mem_wstrb; nonzero = write */
    input  wire [31:0] wdata,
    output reg  [31:0] rdata,    /* combinational */
    output wire        irq
);

    /* ---------------- bus decode ----------------
     * addr[3:2] picks the word: 00 ADDR, 01 INFO, 10 PEND, 11 unused (0xC).
     */
    localparam [1:0] SEL_ADDR = 2'b00,
                      SEL_INFO = 2'b01,
                      SEL_PEND = 2'b10;

    wire [1:0] reg_sel = addr[3:2];
    wire       wr      = |wstrb;

    wire pend_write = sel && wr && (reg_sel == SEL_PEND);

    /* Per-byte write enable, replicated to bit granularity -- only byte 0
     * of PEND is ever written in practice, but this mirrors gpio_in.v's
     * byte_mask exactly rather than special-casing a single byte. */
    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};

    /* ---------------- ADDR / INFO (RO, first fault only) ----------------
     * Reset choice: both are don't-care while PEND[0] is clear (nothing has
     * happened yet), so resetting them to 0 is purely cosmetic -- picked
     * for a clean waveform and a deterministic testbench compare, not
     * because 0 means anything as a captured address.
     */
    reg [31:0] fault_addr_r;
    reg        fault_write_r;
    reg        fault_instr_r;

    /* ---------------- PEND (RW1C) ----------------
     * bit 0: a fault is recorded -- set on any `fault`, regardless of
     *        whether one was already pending; set-wins-over-clear, exactly
     *        as gpio_in.v's PEND does: `fault` is ORed in *after* the
     *        write-1-to-clear mask is applied to the same update, so a
     *        fault landing the same cycle as a clear of this bit is not
     *        lost.
     * bit 1: overflow -- another fault arrived while bit 0 was ALREADY set.
     *        "Already set" is evaluated post-clear (pend[0] with this
     *        cycle's W1C applied), not the raw registered value: a fault
     *        landing the same cycle software clears bit 0 is treated as a
     *        fresh first fault (case A below), not folded into overflow of
     *        the fault that is being acknowledged that very cycle.
     *
     * This split is what makes first-fault-wins interact correctly with
     * W1C:
     *   A. bit 0 clear (or just cleared this cycle) when `fault` hits ->
     *      this is the new first fault: latch ADDR/INFO.
     *   B. bit 0 still set (not cleared this cycle) when `fault` hits ->
     *      overflow: bump PEND[1], leave ADDR/INFO alone.
     */
    reg [1:0] pend;

    wire [1:0] w1c_mask       = pend_write ? (wdata[1:0] & byte_mask[1:0]) : 2'b00;
    wire       pend0_survives = pend[0] & ~w1c_mask[0]; /* bit 0 after this cycle's clear, before `fault` */

    wire first_fault = fault && !pend0_survives; /* case A */
    wire overflow    = fault && pend0_survives;  /* case B */

    wire [1:0] hit = {overflow, fault};

    always @(posedge clk) begin
        if (!resetn) pend <= 2'b00;
        else         pend <= (pend & ~w1c_mask) | hit;
    end

    always @(posedge clk) begin
        if (!resetn) begin
            fault_addr_r  <= 32'h0000_0000;
            fault_write_r <= 1'b0;
            fault_instr_r <= 1'b0;
        end else if (first_fault) begin
            fault_addr_r  <= fault_addr;
            fault_write_r <= fault_is_write;
            fault_instr_r <= fault_is_instr;
        end
    end

    assign irq = |pend;

    /* ---------------- reads (combinational, always ready) ---------------- */
    always @* begin
        rdata = 32'h0000_0000;
        case (reg_sel)
            SEL_ADDR: rdata = fault_addr_r;
            SEL_INFO: rdata = {30'b0, fault_instr_r, fault_write_r};
            SEL_PEND: rdata = {30'b0, pend[1], pend[0]};
            default:  ; /* 0xC and anything else reads 0 */
        endcase
    end

endmodule
