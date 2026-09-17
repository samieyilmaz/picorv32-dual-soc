/* Memory-mapped SPI master for an external device on a Pmod port, decoded at
 * SPI_BASE = 0x4002_1000 (rtl/soc.v). Register map and rationale:
 * README.md, "SPI master (Pmod JA)".
 *
 * This is unrelated to rtl/vendor/spimemio.v, which is wired dedicated to
 * the onboard boot flash and its own XIP/bitbang modes -- this block talks
 * to whatever is plugged into the Pmod header.
 *
 * Interface mirrors rtl/vendor/simpleuart.v's reg_*_we/di/do style (three
 * independently-selected registers) rather than gpio_in.v's single sel+addr
 * style, because that is what lets the third register offset (+0xC) stay
 * genuinely undecoded in rtl/soc.v -- see the DATA register note below and
 * the UART_BASE+0x8 precedent in rtl/soc.v/README.md.
 *
 * Registers (all three individually decoded 4 B windows in rtl/soc.v):
 *
 *   +0x0  DIV   RW  clock divider: SCK = clk / (2*(DIV+1)). DIV=0 -> clk/2
 *                   (25 MHz at the SoC's 50 MHz, the same rate spimemio
 *                   drives the boot flash at). Byte-strobed like
 *                   simpleuart's cfg_divider. Reset 0.
 *   +0x4  CTRL  RW  bit0 CPOL, bit1 CPHA (standard SPI mode 0-3), bit2 CS
 *                   (1 = assert chip select -- drives spi_cs_n low), bit3 DC
 *                   and bit4 RST: plain GPIO riding on this register for an
 *                   attached display's control pins (e.g. ST7789 on Pmod
 *                   JA's top row) -- direct levels onto spi_dc/spi_rst, no
 *                   inversion and no relation to CPOL/CPHA/the shift state
 *                   machine, unlike CS. Bits 31:5 reserved, read 0. Reset 0
 *                   (mode 0, CS deasserted, DC/RST both low).
 *   +0x8  DATA  RW  write: shift wdata[7:0] out MSB-first while shifting a
 *                   byte in from spi_miso; the bus stalls (reg_data_wait,
 *                   wired to hold mem_ready low in rtl/soc.v) until the
 *                   8-bit transfer completes -- the same blocking contract
 *                   simpleuart's DATA register has for transmit. Read: the
 *                   last byte shifted in, combinational, no side effect,
 *                   no stall.
 *   +0xC  --    --  reserved for a future STATUS/IRQ register, deliberately
 *                   not decoded in rtl/soc.v -- an access there falls
 *                   through to unmapped_sel/BUSFAULT (IRQ 5) instead of
 *                   quietly reading zero, exactly like UART_BASE+0x8.
 *
 * CS is a plain software-managed bit (the same manual idea spimemio's own
 * bitbang mode uses via SPICFG_CFG_CSB), so a multi-byte transfer is:
 * CTRL |= CS; DATA = b0; rx0 = DATA; DATA = b1; rx1 = DATA; ...; CTRL &= ~CS.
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
 * reflects tx_sr[7]; DATA reads back rx_sr, which holds the complete byte
 * from the last sample edge onward (edge 14 for CPHA=0, edge 15 for
 * CPHA=1) -- either way, already final by the time DONE is reached.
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
    output wire [31:0]  reg_data_do,
    output wire         reg_data_wait,

    output wire        spi_sck,
    output wire        spi_mosi,
    input  wire        spi_miso,
    output wire        spi_cs_n,
    output wire        spi_dc,
    output wire        spi_rst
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
     * the bus but there is nothing above bit 4 to write, so only we[0] is
     * consulted -- a write that touches only bytes 1-3 (e.g. wstrb=4'b1110)
     * is legal and simply leaves CTRL unchanged, same as SEG7's unused
     * byte 3 in rtl/seg7.v.
     */
    reg [4:0] ctrl;
    localparam CPOL_BIT = 0, CPHA_BIT = 1, CS_BIT = 2, DC_BIT = 3, RST_BIT = 4;

    always @(posedge clk) begin
        if (!resetn)                ctrl <= 5'b00000;
        else if (reg_ctrl_we[0])    ctrl <= reg_ctrl_di[4:0];
    end

    assign reg_ctrl_do = {27'b0, ctrl};
    assign spi_cs_n    = ~ctrl[CS_BIT];
    assign spi_dc      = ctrl[DC_BIT];
    assign spi_rst     = ctrl[RST_BIT];

    /* ---------------- transfer state machine ---------------- */

    localparam [1:0] IDLE = 2'd0, SHIFT = 2'd1, DONE = 2'd2;

    reg  [1:0]  state;
    reg  [7:0]  tx_sr;
    reg  [7:0]  rx_sr;
    reg  [3:0]  edge_cnt;   /* 0..15: two edges per bit, 8 bits */
    reg  [31:0] half_cnt;
    reg         sck_r;

    wire start        = reg_data_we && (state == IDLE);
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

    always @(posedge clk) begin
        if (!resetn) begin
            state    <= IDLE;
            tx_sr    <= 8'h00;
            rx_sr    <= 8'h00;
            edge_cnt <= 4'd0;
            half_cnt <= 32'd0;
            sck_r    <= 1'b0;
        end else begin
            case (state)
                IDLE: begin
                    if (start) begin
                        tx_sr    <= reg_data_di[7:0];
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

                        if (is_shift_edge && !suppress_first_shift)
                            tx_sr <= {tx_sr[6:0], 1'b0};
                        if (is_sample_edge) rx_sr <= {rx_sr[6:0], spi_miso};

                        if (last_edge) state    <= DONE;
                        else           edge_cnt <= edge_cnt + 1'b1;
                    end else begin
                        half_cnt <= half_cnt + 1'b1;
                    end
                end

                DONE: begin
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

    assign spi_sck  = (state == SHIFT) ? sck_r : ctrl[CPOL_BIT];
    assign spi_mosi = (state == SHIFT || state == DONE) ? tx_sr[7] : 1'b0;
    assign reg_data_do = {24'b0, rx_sr};

endmodule
