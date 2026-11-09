/* 4-digit multiplexed 7-segment display driver for the Basys 3 onboard
 * display, decoded at 0x4002_0C00 (SEG7_BASE in rtl/soc.v). Register map
 * and rationale: docs/peripherals.md, "7-segment display".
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
 * DATA layout (single RW register, the only one decoded -- bits [31:20]
 * read 0 and ignore writes, like the LED register in soc.v):
 *
 *   [15:0]  four hex digits, hex-decoded to segment patterns in HDL;
 *           DATA[4n+3:4n] is digit n, digit 0 = rightmost = an_n[0]
 *   [19:16] decimal points, DATA[16+n] = DP of digit n, 1 = lit
 *
 * Bus side is combinational and always ready, same contract as LED
 * (rtl/gpio_out.v) and gpio_in: no wait states, no read side effects, a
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
     * (same clamp as gpio_in.v's SAMPLE_CYCLES). */
    localparam integer CNTW = (SCAN_CYCLES <= 1) ? 1 : $clog2(SCAN_CYCLES);

    /* ---------------- DATA register ----------------
     * [15:0] hex value, [19:16] DP enables; see the file header. Written
     * byte-wise off wstrb like LED (rtl/gpio_out.v), so partial stores
     * compose the way LED's do.
     */
    reg [19:0] data;

    wire is_write = |wstrb;

    always @(posedge clk) begin
        if (!resetn) begin
            data <= 20'b0;
        end else if (sel && is_write) begin
            if (wstrb[0]) data[ 7:0] <= wdata[ 7:0];
            if (wstrb[1]) data[15:8] <= wdata[15:8];
            if (wstrb[2]) data[19:16] <= wdata[19:16];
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

    /* ---------------- hex -> 7-segment ----------------
     * Active-low patterns for seg_n[6:0] (bit 0 = A .. bit 6 = G), the
     * standard 0-F table: a cleared bit lights that segment.
     */
    function [6:0] hex7;
        input [3:0] n;
        begin
            case (n)
                4'h0: hex7 = 7'b1000000;  /* abcdef. */
                4'h1: hex7 = 7'b1111001;  /* ...bc.. */
                4'h2: hex7 = 7'b0100100;  /* a.de.g. */
                4'h3: hex7 = 7'b0110000;  /* a..cdg. */
                4'h4: hex7 = 7'b0011001;  /* .b.c.fg */
                4'h5: hex7 = 7'b0010010;  /* a.cd.fg */
                4'h6: hex7 = 7'b0000010;  /* a.cdefg */
                4'h7: hex7 = 7'b1111000;  /* a.bc... */
                4'h8: hex7 = 7'b0000000;  /* abcdefg */
                4'h9: hex7 = 7'b0010000;  /* abcd.fg */
                4'hA: hex7 = 7'b0001000;  /* abc.efg */
                4'hB: hex7 = 7'b0000011;  /* ..cdefg */
                4'hC: hex7 = 7'b1000110;  /* a..def. */
                4'hD: hex7 = 7'b0100001;  /* .bcde.g */
                4'hE: hex7 = 7'b0000110;  /* a..defg */
                4'hF: hex7 = 7'b0001110;  /* a...efg */
            endcase
        end
    endfunction

    /* ---------------- pad registers ----------------
     * Reloaded only on strobe, together, so the anode one-hot and the
     * cathode pattern for the newly selected digit hit the pins on the
     * same edge. Reset blanks the panel: all anodes off is the safe state
     * (no digit sinks current through a shared cathode pattern it did not
     * ask for) -- but that alone only holds until the first scan strobe,
     * 1 ms later: data resets to 20'b0, decoding as digit "0" on every
     * digit, so without the "used" gate below the panel would start
     * showing "0000" on its own even if firmware never touches SEG7 at
     * all. "used" latches true on the first real DATA write and keeps
     * the pad registers frozen at their blanked reset value until then --
     * the panel stays dark for any program that never uses it, not just
     * for the first millisecond.
     */
    reg used;

    always @(posedge clk) begin
        if (!resetn)              used <= 1'b0;
        else if (sel && is_write) used <= 1'b1;
    end

    reg [7:0] seg_r;
    reg [3:0] an_r;

    always @(posedge clk) begin
        if (!resetn) begin
            seg_r <= 8'hFF;
            an_r  <= 4'hF;
        end else if (strobe && used) begin
            seg_r <= {~data[16 + digit], hex7(data[digit*4 +: 4])};
            an_r  <= ~(4'b0001 << digit);
        end
    end

    assign seg_n = seg_r;
    assign an_n  = an_r;

    /* ---------------- read (combinational, always ready) ---------------- */
    always @* begin
        rdata = {12'b0, data};
    end

endmodule
