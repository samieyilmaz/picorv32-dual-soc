/* 4-digit multiplexed 7-segment scanner for the Basys 3 onboard display,
 * decoded at 0x4002_0C00 (SEG7_BASE in rtl/soc/soc.v). Register map and
 * rationale: docs/peripherals.md, "7-segment display".
 *
 * The panel is the common-anode multiplexed kind: all four digits share the
 * 8 segment cathode pins (A..G + DP, a segment lights when its cathode is
 * LOW), and each digit has its own anode pin (a digit is enabled when its
 * anode is LOW -- the board drives the anodes through PNP transistors).
 * Only one digit can be lit at a time, so the block scans: digit n is
 * driven for SCAN_CYCLES clocks, then digit n+1, round-robin. With the
 * default 50000 (1 ms at 50 MHz) each digit re-lights at 250 Hz -- well
 * above flicker, far below anything that stresses the phosphor-free LEDs.
 * The multiplexing lives here, in HDL, exactly so firmware never has to
 * race the scan: software writes one register, the hardware does the rest.
 *
 * What this block does NOT do is decide what a digit looks like. DATA holds
 * the raw segment pattern of every digit; the font (hex, decimal, "-",
 * "E", ...) is firmware's business, fw/devices/seg7/.
 *
 * DATA layout (single RW register, the only one decoded):
 *
 *   [8n+6:8n] segments A..G of digit n, bit 8n = A .. bit 8n+6 = G,
 *             1 = lit; digit 0 = rightmost = an_n[0]
 *   [8n+7]    decimal point of digit n, 1 = lit
 *
 * Reset value 0 is "everything dark", so the panel stays blank until
 * firmware writes it: with every segment bit clear the cathodes all sit
 * high and no digit sinks current, whichever anode the scan has selected.
 *
 * Bus side is combinational and always ready, same contract as LED
 * (rtl/gpio/gpio.v) and the other GPIO blocks: no wait states, no read side effects, a
 * transfer sampled twice is harmless.
 *
 * Outputs change only on a scan-strobe edge (never mid-digit), so the pad
 * drivers see a clean registered anode/cathode pair and ghosting between
 * adjacent digits is limited to the one-clock anode/cathode turnaround
 * that both update on -- invisible at 1 ms per digit.
 */

module seg7 #(
    /* Clocks one digit stays lit before the scan moves on. 50000 = 1 ms at
     * 50 MHz (soc.v does not override it); the testbench shrinks it. */
    parameter integer SCAN_CYCLES = 50000
) (
    input  wire        clk,
    input  wire        resetn,

    input  wire        sel,      /* mem_valid && block address match */
    input  wire [3:0]  wstrb,    /* mem_wstrb; nonzero = write */
    input  wire [31:0] wdata,
    output reg  [31:0] rdata,    /* combinational */

    /* Segment cathodes, active low: seg_n[0]=A .. seg_n[6]=G, seg_n[7]=DP,
     * in the CA..CG,DP order the Basys 3 silkscreen and xdc use. */
    output wire [7:0]  seg_n,
    /* Digit anodes, active low: an_n[n] enables digit n, digit 0 = rightmost. */
    output wire [3:0]  an_n
);

    /* $clog2(1) = 0, which would size scan_cnt to a 0-bit reg; clamp to 1
     * so degenerate SCAN_CYCLES values used in a testbench still work
     * (same clamp as gpio.v's SAMPLE_CYCLES). */
    localparam integer CNTW = (SCAN_CYCLES <= 1) ? 1 : $clog2(SCAN_CYCLES);

    /* ---------------- DATA register ----------------
     * One byte of raw segment bits per digit; see the file header. Written
     * byte-wise off wstrb like LED (rtl/gpio/gpio.v), so partial stores
     * compose the way LED's do.
     */
    reg [31:0] data;

    wire is_write = |wstrb;

    always @(posedge clk) begin
        if (!resetn) begin
            data <= 32'b0;
        end else if (sel && is_write) begin
            if (wstrb[0]) data[ 7: 0] <= wdata[ 7: 0];
            if (wstrb[1]) data[15: 8] <= wdata[15: 8];
            if (wstrb[2]) data[23:16] <= wdata[23:16];
            if (wstrb[3]) data[31:24] <= wdata[31:24];
        end
    end

    /* ---------------- scan ----------------
     * A free-running prescaler wraps every SCAN_CYCLES clocks; on the wrap
     * the digit counter advances and the pad registers reload for the new
     * digit. Nothing else ever touches the outputs, so a DATA write shows
     * up on the display at the next strobe, at most one digit period later.
     */
    reg [CNTW-1:0] scan_cnt;
    wire strobe = (scan_cnt == SCAN_CYCLES - 1);

    always @(posedge clk) begin
        if (!resetn)     scan_cnt <= {CNTW{1'b0}};
        else if (strobe) scan_cnt <= {CNTW{1'b0}};
        else              scan_cnt <= scan_cnt + 1'b1;
    end

    reg [1:0] digit;

    always @(posedge clk) begin
        if (!resetn)     digit <= 2'b00;
        else if (strobe) digit <= digit + 1'b1;
    end

    /* ---------------- pad registers ----------------
     * Reloaded only on strobe, together, so the anode one-hot and the
     * cathode pattern for the newly selected digit hit the pins on the
     * same edge. Reset blanks the panel (all anodes off, all cathodes
     * high); after reset DATA is 0, which keeps every cathode high on every
     * digit, so the panel stays dark until firmware writes it. The pads are
     * active low, the register is active high: the inversion is here.
     */
    reg [7:0] seg_r;
    reg [3:0] an_r;

    always @(posedge clk) begin
        if (!resetn) begin
            seg_r <= 8'hFF;
            an_r  <= 4'hF;
        end else if (strobe) begin
            seg_r <= ~data[digit*8 +: 8];
            an_r  <= ~(4'b0001 << digit);
        end
    end

    assign seg_n = seg_r;
    assign an_n  = an_r;

    /* ---------------- read (combinational, always ready) ---------------- */
    always @* begin
        rdata = data;
    end

endmodule
