/* Memory-mapped I2C master for an external device on Pmod JB's top row
 * (JB7/JB8), decoded at I2C_BASE = 0x4002_2000 (rtl/soc/soc.v). Register map and
 * rationale: docs/peripherals.md, "I2C master (Pmod JB top row)".
 *
 * This is a from-scratch port of the *protocol* implemented by
 * https://github.com/chance189/I2C_Master (START/address/ACK-NACK/STOP
 * bit-banging over open-drain SCL/SDA) onto this SoC's own bus shape --
 * not a line-for-line translation of that module. That reference exposes
 * an async req_trans/busy handshake sized for one specific sensor
 * (ADT7420); this block instead follows spi_master.v's contract exactly:
 * a register write/read blocks the bus (reg_*_wait, wired to hold
 * mem_ready low in rtl/soc/soc.v) until the requested bus action is actually
 * on the wire, so firmware never polls a busy flag -- "the hardware does
 * the blocking for you", the same idea spi.h's header comment states for
 * SPI.
 *
 * Registers (three individually decoded 4 B windows in rtl/soc/soc.v, same
 * reg_*_we/di/do shape as spi_master.v/simpleuart.v -- see the DATA
 * register note below and the UART_BASE+0x8 precedent in rtl/soc/soc.v):
 *
 *   +0x0  DIV   RW  clock divider: each of the 3 internal phases a bit (or
 *                   a START/STOP edge) is built from lasts DIV+1 clk
 *                   cycles -- see "timing" below. Byte-strobed like
 *                   spi_master.v's DIV. Reset 0.
 *   +0x4  CTRL  RW  bit0 START: write 1 to issue a START condition (or a
 *                   repeated START, if a transaction is already open --
 *                   the sequence is identical either way, see below).
 *                   Self-clearing pulse: reads back 0 once placed, and the
 *                   write itself blocks (reg_ctrl_wait) until it is. Bit1
 *                   STOP: write 1 to issue a STOP condition, same
 *                   self-clearing/blocking shape. Bit0 wins if a single
 *                   write sets both (undefined-but-harmless to do so --
 *                   don't). Bit2 NACK: a plain level bit, not a pulse --
 *                   set it before the *last* DATA read of a multi-byte
 *                   read so that read drives a NACK instead of an ACK on
 *                   its 9th clock; updated immediately, no blocking, same
 *                   as spi_master.v's CS bit. Bit3 RXACK, read-only:
 *                   latched after every DATA *write* completes -- 0 = the
 *                   slave ACKed (pulled SDA low on the 9th clock), 1 = it
 *                   NACKed (no device at that address, or it rejected the
 *                   byte). A CTRL write that sets neither bit0 nor bit1
 *                   (e.g. only touching NACK) never engages the state
 *                   machine at all and is a plain single-cycle write, same
 *                   as spi_master.v's CTRL always was. Bits 31:4 reserved,
 *                   read 0.
 *   +0x8  DATA  RW  write: transmit wdata[7:0] MSB-first (an address byte
 *                   formed by the caller as (addr7<<1)|rw, or a data
 *                   byte), then sample the slave's ACK/NACK on the 9th
 *                   clock into CTRL.RXACK. Read: receive one byte
 *                   MSB-first from the slave, driving ACK on the 9th
 *                   clock (or NACK if CTRL.NACK is set beforehand) and
 *                   returning the byte. Either direction stalls the bus
 *                   (reg_data_wait) for the whole 9-clock exchange, the
 *                   same blocking contract spi_master.v's DATA has for an
 *                   8-bit transfer -- this is the one register in this
 *                   block where a plain bus *read* has a hardware side
 *                   effect (it drives a real I2C transfer), the same
 *                   shape simpleuart's reg_dat_re already has for RX.
 *   +0xC  --    --  reserved for a future STATUS/IRQ register, deliberately
 *                   not decoded in rtl/soc/soc.v -- an access there falls
 *                   through to unmapped_sel/BUSFAULT (IRQ 5), exactly like
 *                   spi_master.v's own +0xC.
 *
 * A multi-byte transaction is therefore, e.g. a 1-byte write to a register
 * on an 8-bit-sub-address device:
 *
 *   I2C->CTRL = I2C_CTRL_START;             // START (blocks until placed)
 *   I2C->DATA = (addr << 1) | 0;            // slave address, write
 *   if (I2C->CTRL & I2C_CTRL_RXACK) goto error;   // no such device
 *   I2C->DATA = reg;                        // register/sub-address byte
 *   I2C->DATA = value;                      // data byte
 *   I2C->CTRL = I2C_CTRL_STOP;              // STOP (blocks until placed)
 *
 * and a repeated-start read is the same START/address/… sequence issued a
 * second time (with the address byte's LSB set for read) before the STOP,
 * setting CTRL.NACK just ahead of the last DATA read of the run.
 *
 * ---------------- electrical model ----------------
 * SCL and SDA are true open-drain, like the QSPI flash lines in rtl/soc/soc.v/
 * board/basys3/top.v: this module only ever *drives low* (i2c_*_oe = 1) or
 * *releases* (i2c_*_oe = 0, relying on the board's external pull-ups to
 * pull the line high) -- it never drives a line high itself. Unlike the
 * flash lines there is no separate "do" data output: since open-drain can
 * only ever pull low, "the bit value" and "whether to drive" collapse into
 * one oe signal (oe = drive-low-for-a-0-bit, release-for-a-1-bit).
 * i2c_sda_i is the only input -- the live SDA level, sampled for both
 * byte reads and ACK/NACK. There is no clock-stretching support (no
 * i2c_scl_i readback): SCL only ever moves under this master's own
 * control, on this module's own DIV-derived timing, matching the ported
 * reference, which does not support it either -- pick DIV generously
 * enough for the slowest device on the bus, same requirement the
 * reference's header comment calls out for its own fixed constants.
 *
 * ---------------- timing ----------------
 * A single tick generator (cnt/div/tick, identical in shape to
 * spi_master.v's half_cnt/div/tick) provides one DIV+1-cycle "phase"
 * delay; every state below lasts exactly one phase. A bit period (there
 * are 9 per byte: 8 data bits then the ACK/NACK bit) is 2 phases -- BIT_A
 * with SCL held low, BIT_B with SCL released high -- so tLOW ~= tHIGH,
 * comfortably inside the I2C spec's minimum-tLOW/tHIGH requirements at
 * any speed grade a real bus would use this at. A START or STOP condition
 * is 3 phases.
 * SDA only ever changes while SCL is being (re)asserted low in the same
 * state (or, for the START/STOP edge itself, is the deliberate edge) --
 * never while SCL has been stably released high for a full phase -- so no
 * state here can produce a spurious START/STOP. That includes the
 * repeated START from a parked bus: SDA is released while SCL is still
 * held low (START_A), SCL is released only once SDA has had its phase to
 * rise (START_B), and only then does SDA fall while SCL is high (START_C,
 * the edge). Releasing both from the parked state in one clock, as an
 * earlier version did, let the two pull-ups race: a slave whose SCL
 * crosses VIH first observes SDA rising while SCL is high -- a STOP -- in
 * the middle of what was meant to be a repeated START.
 *
 * ---------------- state machine ----------------
 * IDLE dispatches on whichever register write/read is pending (CTRL.START,
 * CTRL.STOP, a DATA write, or a DATA read) into one of three independent
 * phase sequences, all converging on DONE (exactly one cycle, mirroring
 * spi_master.v's own DONE -- see its header comment for why that is
 * provably one cycle and never two) before returning to IDLE. IDLE's own
 * pad output depends on bus_open (set at a START's DONE, cleared at a
 * STOP's DONE): parked (both lines driven low) while a transaction is
 * open, released only once it is genuinely idle. This matters for two
 * back-to-back DATA writes/reads with no START/STOP between them (e.g.
 * mcp4725_write()'s address byte then two data bytes, all one open
 * transaction) -- each one passes back through IDLE, and without the
 * parked case there SCL would release for exactly one cycle and then
 * immediately re-assert low for the next byte's BIT_A, a glitch too
 * short to be a real bus condition but long enough for some devices to
 * latch as a spurious extra clock edge, shifting every bit after it.
 *
 *   START_A -> START_B -> START_C -> DONE
 *     release SDA (held low with the parked bus if this is a repeated
 *     START, a no-op settle if the bus is idle) -> release SCL, so it
 *     rises while SDA is already stably high -> drive SDA low while SCL
 *     is released/high (the START edge) -> done, where the S_DONE park
 *     drives SCL low again (ready for a byte's BIT_A).
 *
 *   STOP_A -> STOP_B -> STOP_C -> DONE
 *     drive both lines low (a known starting point) -> release SCL, wait
 *     a phase (SCL settles high, SDA still held low) -> release SDA while
 *     SCL is high (the STOP edge) -> done.
 *
 *   BIT_A -> BIT_B -> (loop to BIT_A for the next bit, or DONE after the
 *   9th) -- one iteration per bit (8 data bits MSB-first, then the 9th
 *   ACK/NACK bit), reused for both DATA write and DATA read:
 *     BIT_A: drive SCL low and set SDA to this bit's value (see
 *       bit_sda_oe below); BIT_B: release SCL (rises), hold SDA, then on
 *       the phase's tick sample i2c_sda_i (write op's ACK/NACK bit, or a
 *       read op's data bits) and advance to the next bit or DONE.
 *
 * Which side drives SDA, per op and per bit index, is exactly the mirror
 * image of the other: a DATA write drives bits 0..7 from tx_sr and
 * releases for the slave to drive bit 8 (the ACK); a DATA read releases
 * for the slave to drive bits 0..7 and drives bit 8 itself (ACK unless
 * CTRL.NACK, then NACK) -- bit_sda_oe below computes exactly that.
 */

module i2c_master (
    input  wire        clk,
    input  wire        resetn,

    input  wire [3:0]  reg_div_we,   /* mem_wstrb when DIV is  selected+written, else 0 */
    input  wire [31:0] reg_div_di,
    output wire [31:0] reg_div_do,

    input  wire [3:0]  reg_ctrl_we,  /* mem_wstrb when CTRL is selected+written, else 0 */
    input  wire [31:0] reg_ctrl_di,
    output wire [31:0] reg_ctrl_do,
    output wire        reg_ctrl_wait,

    input  wire         reg_data_we,   /* DATA selected && is_write */
    input  wire         reg_data_re,   /* DATA selected && !is_write */
    input  wire [31:0]  reg_data_di,
    output wire [31:0]  reg_data_do,
    output wire         reg_data_wait,

    output wire        i2c_scl_oe,   /* 1 = drive SCL low (open-drain), 0 = release */
    output wire        i2c_sda_oe,   /* 1 = drive SDA low (open-drain), 0 = release */
    input  wire        i2c_sda_i     /* live SDA level */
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

    /* ---------------- CTRL: NACK (level) / RXACK (status) ----------------
     * Only byte 0 carries real bits -- same "only we[0] matters" shape as
     * spi_master.v's CTRL. START/STOP (bits 0/1) are pulses consumed
     * directly by the state machine below, never stored here -- CTRL's
     * readback always presents 0 for them (see reg_ctrl_do below). */
    reg nack_reg;
    reg rxack_reg;

    always @(posedge clk) begin
        if (!resetn)             nack_reg <= 1'b0;
        else if (reg_ctrl_we[0]) nack_reg <= reg_ctrl_di[2];
    end

    /* ---------------- transfer state machine ---------------- */

    localparam [3:0]
        S_IDLE    = 4'd0,
        S_START_A = 4'd1,
        S_START_B = 4'd2,
        S_START_C = 4'd3,
        S_STOP_A  = 4'd4,
        S_STOP_B  = 4'd5,
        S_STOP_C  = 4'd6,
        S_BIT_A   = 4'd7,
        S_BIT_B   = 4'd8,
        S_DONE    = 4'd9;

    localparam [1:0]
        OP_START = 2'd0,
        OP_STOP  = 2'd1,
        OP_WRITE = 2'd2,
        OP_READ  = 2'd3;

    reg  [3:0]  state;
    reg  [1:0]  op;
    reg  [3:0]  bitcnt;   /* 0..8: 8 data bits then the ACK/NACK bit */
    reg  [7:0]  tx_sr;
    reg  [7:0]  rx_sr;
    reg  [31:0] cnt;

    /* Set once a START has been placed on the bus, cleared once a STOP
     * has -- i.e. "is a transaction currently open". S_IDLE's pad output
     * below consults this: consecutive DATA writes/reads with no
     * intervening START/STOP (e.g. mcp4725_write()'s address byte then
     * two data bytes) pass back through S_IDLE between each one, and
     * without this, S_IDLE unconditionally released both lines there --
     * for one cycle, SCL would be commanded to rise and then immediately
     * fall again before the next byte's S_BIT_A, an uncontrolled glitch
     * a real device's input can latch as a spurious extra clock edge,
     * shifting every bit after it. Keeping the lines parked (driven low,
     * same as S_BIT_A/S_START_C) through S_IDLE while a transaction is
     * open avoids the glitch entirely; S_IDLE still releases both lines
     * when the bus is genuinely idle (reset, or after a real STOP), so a
     * fresh START still sees the released-high precondition it expects. */
    reg bus_open;

    wire tick = (cnt == div);

    wire start_pulse = reg_ctrl_we[0] && reg_ctrl_di[0] && (state == S_IDLE);
    wire stop_pulse  = reg_ctrl_we[0] && reg_ctrl_di[1] && !reg_ctrl_di[0] && (state == S_IDLE);
    wire write_pulse = reg_data_we && (state == S_IDLE);
    wire read_pulse  = reg_data_re && (state == S_IDLE);

    wire ctrl_pulse_requested = reg_ctrl_we[0] && (reg_ctrl_di[0] || reg_ctrl_di[1]);
    assign reg_ctrl_wait = ctrl_pulse_requested && (state != S_DONE);
    assign reg_data_wait = (reg_data_we || reg_data_re) && (state != S_DONE);

    /* Which way SDA points for the *current* bit, valid only while
     * op is WRITE or READ (S_BIT_A/S_BIT_B, and S_DONE reached from one of
     * them -- see the header comment on why DONE also needs this).
     * WRITE: master drives bits 0..7 from tx_sr, releases for the slave's
     * ACK (bit 8). READ: master releases for the slave's bits 0..7,
     * drives the ACK/NACK bit 8 itself (nack_reg picks which). */
    wire bit_master_drives = (op == OP_WRITE) ? (bitcnt != 4'd8) : (bitcnt == 4'd8);
    wire bit_value         = (op == OP_WRITE) ? tx_sr[7] : nack_reg;
    wire bit_sda_oe        = bit_master_drives & ~bit_value;

    always @(posedge clk) begin
        if (!resetn) begin
            state    <= S_IDLE;
            op       <= OP_START;
            bitcnt   <= 4'd0;
            tx_sr    <= 8'h00;
            rx_sr    <= 8'h00;
            cnt      <= 32'd0;
            rxack_reg <= 1'b0;
            bus_open  <= 1'b0;
        end else begin
            if (state == S_DONE) begin
                if (op == OP_START) bus_open <= 1'b1;
                else if (op == OP_STOP) bus_open <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    cnt <= 32'd0;
                    if (start_pulse) begin
                        op <= OP_START; state <= S_START_A;
                    end else if (stop_pulse) begin
                        op <= OP_STOP; state <= S_STOP_A;
                    end else if (write_pulse) begin
                        op <= OP_WRITE; tx_sr <= reg_data_di[7:0]; bitcnt <= 4'd0; state <= S_BIT_A;
                    end else if (read_pulse) begin
                        op <= OP_READ; bitcnt <= 4'd0; state <= S_BIT_A;
                    end
                end

                S_START_A: if (tick) begin cnt <= 0; state <= S_START_B; end else cnt <= cnt + 1'b1;
                S_START_B: if (tick) begin cnt <= 0; state <= S_START_C; end else cnt <= cnt + 1'b1;
                S_START_C: if (tick) begin cnt <= 0; state <= S_DONE;    end else cnt <= cnt + 1'b1;

                S_STOP_A: if (tick) begin cnt <= 0; state <= S_STOP_B; end else cnt <= cnt + 1'b1;
                S_STOP_B: if (tick) begin cnt <= 0; state <= S_STOP_C; end else cnt <= cnt + 1'b1;
                S_STOP_C: if (tick) begin cnt <= 0; state <= S_DONE;   end else cnt <= cnt + 1'b1;

                S_BIT_A: if (tick) begin cnt <= 0; state <= S_BIT_B; end else cnt <= cnt + 1'b1;
                S_BIT_B: begin
                    if (tick) begin
                        cnt <= 0;
                        if (op == OP_READ && bitcnt < 4'd8)
                            rx_sr <= {rx_sr[6:0], i2c_sda_i};
                        if (op == OP_WRITE && bitcnt < 4'd8)
                            tx_sr <= {tx_sr[6:0], 1'b0};
                        if (op == OP_WRITE && bitcnt == 4'd8)
                            rxack_reg <= i2c_sda_i;

                        if (bitcnt == 4'd8) begin
                            state <= S_DONE;
                        end else begin
                            bitcnt <= bitcnt + 1'b1;
                            state  <= S_BIT_A;
                        end
                    end else begin
                        cnt <= cnt + 1'b1;
                    end
                end

                S_DONE: state <= S_IDLE;

                default: state <= S_IDLE;
            endcase
        end
    end

    /* ---------------- pad outputs (combinational, per state) ---------------- */

    reg scl_oe_r, sda_oe_r;

    always @* begin
        scl_oe_r = 1'b1;  /* default: driven low (never reached -- every state below is listed) */
        sda_oe_r = 1'b1;
        case (state)
            S_IDLE: begin
                if (bus_open) begin scl_oe_r = 1'b1; sda_oe_r = 1'b1; end /* transaction still open: stay parked, no glitch */
                else          begin scl_oe_r = 1'b0; sda_oe_r = 1'b0; end /* genuinely idle: released */
            end
            S_START_A: begin
                /* From a parked bus (repeated START): SCL stays low while
                 * SDA is released, so SDA rises with SCL low -- no STOP can
                 * be decoded. From a genuinely idle bus both lines are
                 * already released, so this is a no-op settle phase. */
                scl_oe_r = bus_open;   /* held low when parked, already released when idle */
                sda_oe_r = 1'b0;
            end
            S_START_B: begin
                /* SCL released only now: it rises while SDA is stably high,
                 * which is a clock, not a STOP (SDA is not rising). */
                scl_oe_r = 1'b0;
                sda_oe_r = 1'b0;
            end
            S_START_C: begin
                /* The START edge: SDA falls while SCL is high. */
                scl_oe_r = 1'b0;
                sda_oe_r = 1'b1;
            end
            S_STOP_A:  begin scl_oe_r = 1'b1; sda_oe_r = 1'b1; end /* known starting point: both low */
            S_STOP_B:  begin scl_oe_r = 1'b0; sda_oe_r = 1'b1; end /* release SCL, settle high; SDA still low */
            S_STOP_C:  begin scl_oe_r = 1'b0; sda_oe_r = 1'b0; end /* STOP edge: SDA rises while SCL high */
            S_BIT_A:   begin scl_oe_r = 1'b1; sda_oe_r = bit_sda_oe; end
            S_BIT_B:   begin scl_oe_r = 1'b0; sda_oe_r = bit_sda_oe; end
            S_DONE: begin
                case (op)
                    OP_START: begin scl_oe_r = 1'b1; sda_oe_r = 1'b1; end /* parks both low: SCL's falling edge ends the START, ready for a byte's BIT_A */
                    OP_STOP:  begin scl_oe_r = 1'b0; sda_oe_r = 1'b0; end /* matches S_STOP_C */
                    default:  begin scl_oe_r = 1'b1; sda_oe_r = bit_sda_oe; end /* WRITE/READ: falling edge ending the ACK/NACK bit */
                endcase
            end
            default: begin scl_oe_r = 1'b0; sda_oe_r = 1'b0; end
        endcase
    end

    assign i2c_scl_oe = scl_oe_r;
    assign i2c_sda_oe = sda_oe_r;

    assign reg_ctrl_do = {28'b0, rxack_reg, nack_reg, 2'b00};
    assign reg_data_do = {24'b0, rx_sr};

endmodule
