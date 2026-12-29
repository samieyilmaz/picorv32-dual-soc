/* The hardware ISP bootloader: docs/boot-fsm-design.md, implemented.
 * The UART in-system programmer at power-on, done by this block with both
 * CPU tiles held in reset until the boot decision is final -- no CPU is
 * involved in booting, and the flash cache inside the held tile is cold at
 * release by construction rather than by discipline. It replaced the
 * project's original C bootloader (fw/boot's boot.c + flash_spi.c, since
 * deleted): the wire protocol is byte-identical to what that program
 * implemented, which is why tools/isp.py never changed a byte. Behaviour
 * notes below that say "the C driver" or "boot.c" refer to that original,
 * kept because they explain where the timings come from.
 *
 * What it owns, in order:
 *
 *   reset -> flash_init (0xFF exit-continuous-read + 0xAB release from
 *            power-down, the two dummy commands the C driver sends)
 *         -> the 2 s sync window, LD14 lit, a rolling 4-byte matcher on RX
 *         -> sync: one ACK, then the command loop -- I/E/F/W/C/G,
 *            byte-identical to boot.c's protocol, with the same 20 ms
 *            per-byte frame watchdog, the same NAK-then-drain, and the
 *            same always-on sync matcher inside the loop
 *         -> no sync: canary read (bitbang READ of the app entry's first
 *            word); erased -> the LD14-blinking programmer, app present ->
 *            release
 *         -> release: restore spimemio's config register (the
 *            flash_release() equivalent: CFG_EN + dummy 8, the register's
 *            reset values), publish BOOTENTRY then BOOTFLAG in BOOTSTS,
 *            raise cpu_release, drop boot_active, go dormant forever
 *
 *   The released core enters the trampoline at PROGADDR_RESET
 *   (fw/boot/trampoline.S: read BOOTFLAG, jump to BOOTENTRY or park), so
 *   the vendor CPU and its fixed reset vector stay untouched, and the
 *   first flash-window fetch is the app's own -- through a cache that was
 *   inside a reset-held tile the whole time.
 *
 * Flash access goes through spimemio's existing bitbang register, exactly
 * like the C driver: soc.v muxes this block's cfg_we/cfg_di ahead of the
 * SPICFG bus slave while boot_active is high, and cfg_do[1] is the live
 * IO1/MISO readback. No pad arbiter, no change to the vendor file, and the
 * memory-map read state machine stays inert because every cfgreg write
 * pulses spimemio's softreset -- the same property the C path relies on.
 *
 * The private UART is a second simpleuart fixed at DIV=48 (a bit
 * is DIV+2 clocks: 1 Mbaud at 50 MHz, the rate isp.py opens). TX pacing is the same trick the C bootloader gets for free
 * from the bus: hold the write strobe until simpleuart accepts it
 * (reg_dat_wait), one byte at a time, back to back.
 */

`default_nettype none

module bootfsm #(
    /* The bootloader's fixed rate; a parameter only so a testbench could
     * shrink the margin counters -- the shipping build always passes 48. */
    parameter integer UART_DIV = 48,

    /* The 2 s sync window. A parameter for the same reason sim targets
     * shrink margins: sim/soc/tb_dual.v starts the app through the REAL boot
     * path (window timeout -> canary -> release -> trampoline) and passes
     * a few hundred cycles here, where the real boards want 100 M -- no
     * host syncs in that test, so the whole window would be dead sim time.
     * sim/soc/tb_isp.v uses the default: its sync lands inside the real
     * window, which is part of what it tests. */
    parameter [31:0] BOOT_WINDOW_CYCLES = 32'd100_000_000
) (
    input  wire        clk,
    input  wire        resetn,

    input  wire        ser_rx,
    output wire        ser_tx,

    output reg         boot_active,   /* high from reset until the release */
    output reg         cpu_release,   /* the tiles' reset gate */
    output reg  [15:0] boot_leds,     /* muxed onto the pins while boot_active */

    output reg  [ 3:0] cfg_we,        /* spimemio cfgreg, muxed ahead of the bus */
    output wire [31:0] cfg_di,
    input  wire [31:0] cfg_do,        /* live: [1] = IO1 / MISO readback */

    output reg         boot_flag,     /* BOOTSTS +0x0 (read by the trampoline) */
    output reg  [31:0] boot_entry     /* BOOTSTS +0x4 */
);

    /* ---------------- constants: the wire protocol's exact values -------
 * (the original C implementation's; isp.py and tb_isp.v carry the same) */

    localparam [31:0] FRAME_IDLE_CYCLES = 32'd1_000_000;      /* 20 ms */
    localparam [31:0] WIP_BUDGET_CYCLES = 32'd3_000_000_000;  /* 60 s: chip-erase max + margin */
    localparam [31:0] SYNC_PATTERN     = 32'hA5_5A_C3_3C;
    localparam [7:0]  ACK              = 8'h06;
    localparam [7:0]  NAK              = 8'h15;
    localparam [31:0] ERASE_ALL_MAGIC  = 32'h53_41_52_45;      /* "ERAS" */
    localparam [31:0] APP_SIZE         = 32'h00_20_0000;      /* 2 MB app region */
    localparam [31:0] FLASH_BASE       = 32'h00_20_0000;      /* its physical base */
    localparam [31:0] CANARY_PHYS      = 32'h00_20_1000;      /* app entry's first word */
    localparam [31:0] APP_ENTRY         = 32'h08_00_1000;
    localparam [7:0]  PROTOCOL_VER     = 8'd2;

    /* 'G' waits 12 bit-times so the ACK's shift register drains before the
     * flash takes the pads for the canary read -- boot.c's rule. */
    localparam [31:0] GO_MARGIN_CYCLES = 12 * (UART_DIV + 2);

    /* ---------------- the private UART ------------------------------------ */

    wire [31:0] uart_dat_do;
    wire        uart_dat_wait;
    reg         uart_dat_we_r;
    reg  [31:0] uart_dat_di_r;

    /* The RX consume strobe: simpleuart's all-ones read-back is its "buffer
     * empty" sentinel (fw/sdk/hal/uart/uart.h explains why it is unambiguous),
     * so a byte is waiting exactly when the read-back is not all-ones; this
     * both takes the byte and clears it, every cycle one is there. */
    wire       rx_stb      = (uart_dat_do != 32'hFFFFFFFF);
    wire [7:0] rx_byte     = uart_dat_do[7:0];
    wire       uart_dat_re = rx_stb;

    simpleuart #(.DEFAULT_DIV(UART_DIV)) uart (
        .clk         (clk),
        .resetn      (resetn),
        .ser_tx      (ser_tx),
        .ser_rx      (ser_rx),
        .reg_div_we  (4'b0000),          /* DIV is the parameter, never written */
        .reg_div_di  (32'b0),
        .reg_div_do  (),
        .reg_dat_we  (uart_dat_we_r),
        .reg_dat_di  (uart_dat_di_r),
        .reg_dat_re  (uart_dat_re),
        .reg_dat_do  (uart_dat_do),
        .reg_dat_wait(uart_dat_wait)
    );

    /* ---------------- the TX engine: bus-stall pacing, one byte at a time -- */

    /* The main FSM presents a byte with a one-cycle strobe; the engine holds
     * reg_dat_we high until simpleuart accepts it (reg_dat_wait low on a
     * cycle the strobe is high) -- the level-held handshake the CPU's bus
     * write gets for free, which is what lets boot.c's send_u32 burst. */
    reg        tx_pending;
    reg  [7:0] tx_hold;
    reg        tx_we_r;
    wire       tx_busy = tx_pending || tx_we_r;

    wire       tx_stb;                   /* driven combinationally by the FSM */
    wire [7:0] tx_data;

    always @(posedge clk) begin
        if (!resetn) begin
            tx_pending <= 1'b0;
            tx_we_r    <= 1'b0;
        end else begin
            if (tx_we_r && !uart_dat_wait) begin
                /* accepted on this edge: the shift register took the byte */
                tx_we_r    <= 1'b0;
                tx_pending <= 1'b0;
            end else if (!tx_we_r && tx_pending) begin
                tx_we_r <= 1'b1;         /* start driving the write */
            end
            if (tx_stb) begin
                tx_hold    <= tx_data;
                tx_pending <= 1'b1;
            end
        end
    end

    always @* begin
        uart_dat_we_r = tx_we_r;
        uart_dat_di_r = {24'b0, tx_hold};
    end

    /* ---------------- the sync matcher (the last 4 bytes, always) --------- */

    reg  [31:0] sync_win;
    wire [31:0] sync_next = {sync_win[23:0], rx_byte};
    wire        sync_hit  = rx_stb && (sync_next == SYNC_PATTERN);

    /* ---------------- CRC32, zlib-exact, one byte per cycle ---------------- */

    function [31:0] crc32_step;
        input [31:0] crc;
        input [7:0]  byte_in;
        reg   [31:0] c;
        integer i;
        begin
            c = crc ^ {24'b0, byte_in};
            for (i = 0; i < 8; i = i + 1)
                c = c[0] ? (c >> 1) ^ 32'hEDB88320 : (c >> 1);
            crc32_step = c;
        end
    endfunction

    /* the wire protocol is little-endian: the value of the last N gathered
     * bytes is the byte-reverse of the shift accumulator */
    function [31:0] bswap;
        input [31:0] v;
        begin
            bswap = {v[7:0], v[15:8], v[23:16], v[31:24]};
        end
    endfunction

    /* ---------------- the W frame's payload buffer ------------------------- */

    (* ram_style = "distributed" *)
    reg [7:0] pbuf [0:255];

    /* ---------------- the flash engine --------------------------------------
     * One op at a time, started by the main FSM with a strobe, running the
     * bit-level script the C driver runs: CS assert, opcode MSB first,
     * [address], [payload: N bytes out of pbuf / N bytes in], CS deassert.
     * Each bit is 4 cycles: drive the word with CLK low, drive CLK high
     * (the flash samples MOSI and starts driving MISO), a settle cycle,
     * then the sample -- the C driver's effective timing (its MISO read
     * happens a bus transaction after the CLK-high store), at a comfortable
     * ~12 MHz SCK, far inside every command's rating. */

    localparam [3:0] FOP_INIT_A  = 4'd0,  /* 0xFF: exit continuous-read    */
                     FOP_INIT_B  = 4'd1,  /* 0xAB: release from power-down  */
                     FOP_JEDEC   = 4'd2,  /* 0x9F: 3 id bytes               */
                     FOP_STATUS  = 4'd3,  /* 0x05: 1 status byte            */
                     FOP_WREN    = 4'd4,  /* 0x06                           */
                     FOP_SE      = 4'd5,  /* 0x20 + 24-bit address          */
                     FOP_CE      = 4'd6,  /* 0xC7, chip erase               */
                     FOP_PP      = 4'd7,  /* 0x02 + addr + N bytes of pbuf  */
                     FOP_READ    = 4'd8,  /* 0x03 + addr + N bytes in       */
                     FOP_RELEASE = 4'd9;  /* the flash_release() CFG write   */

    localparam [7:0] OP_INIT_A = 8'hFF, OP_INIT_B = 8'hAB, OP_JEDEC = 8'h9F,
                     OP_STATUS = 8'h05, OP_WREN = 8'h06, OP_SE = 8'h20,
                     OP_CE = 8'hC7,    OP_PP = 8'h02,   OP_READ = 8'h03;

    /* engine command, latched from these at f_start */
    reg  [3:0]  f_cmd_op;
    reg  [23:0] f_cmd_addr;
    reg  [21:0] f_cmd_cnt;               /* payload bytes: <=256 out, 2 MB in */
    reg  [7:0]  f_cmd_bufidx;            /* PP: first pbuf index to send */

    reg  [3:0]  f_op;
    reg  [23:0] f_addr;
    reg  [21:0] f_cnt;
    reg  [7:0]  f_bufidx;

    reg         f_start_r;
    wire        f_start = f_start_r;
    wire        f_busy;
    wire        f_done;
    wire        f_bstb;                  /* a read byte arrived */
    wire [7:0]  f_bout;

    reg  [2:0]  e_st;
    reg  [7:0]  e_txbyte;                /* the byte being shifted out, MSB first */
    reg  [7:0]  e_shin;
    reg  [2:0]  e_bit;
    reg  [1:0]  e_ph;
    reg  [2:0]  e_stage;                 /* 0 opcode, 1..3 address, 4 payload */
    reg  [21:0] e_idx;                   /* payload byte within the run */
    reg         e_rxmode;                /* the current byte is a read */

    reg  [7:0]  e_opc;
    reg         e_has_addr;
    reg         e_has_pay;

    always @* begin
        case (f_op)
            FOP_INIT_A:  begin e_opc = OP_INIT_A;  e_has_addr = 1'b0; e_has_pay = 1'b0; end
            FOP_INIT_B:  begin e_opc = OP_INIT_B;  e_has_addr = 1'b0; e_has_pay = 1'b0; end
            FOP_JEDEC:   begin e_opc = OP_JEDEC;   e_has_addr = 1'b0; e_has_pay = 1'b1; end
            FOP_STATUS:  begin e_opc = OP_STATUS;  e_has_addr = 1'b0; e_has_pay = 1'b1; end
            FOP_WREN:    begin e_opc = OP_WREN;    e_has_addr = 1'b0; e_has_pay = 1'b0; end
            FOP_SE:      begin e_opc = OP_SE;      e_has_addr = 1'b1; e_has_pay = 1'b0; end
            FOP_CE:      begin e_opc = OP_CE;      e_has_addr = 1'b0; e_has_pay = 1'b0; end
            FOP_PP:      begin e_opc = OP_PP;      e_has_addr = 1'b1; e_has_pay = 1'b1; end
            FOP_RELEASE: begin e_opc = 8'h00;      e_has_addr = 1'b0; e_has_pay = 1'b0; end
            default:     begin e_opc = OP_READ;    e_has_addr = 1'b1; e_has_pay = 1'b1; end  /* FOP_READ */
        endcase
    end

    reg  [7:0]  e_opc_cmd;
    always @* begin
        case (f_cmd_op)
            FOP_INIT_A:  e_opc_cmd = OP_INIT_A;
            FOP_INIT_B:  e_opc_cmd = OP_INIT_B;
            FOP_JEDEC:   e_opc_cmd = OP_JEDEC;
            FOP_STATUS:  e_opc_cmd = OP_STATUS;
            FOP_WREN:    e_opc_cmd = OP_WREN;
            FOP_SE:      e_opc_cmd = OP_SE;
            FOP_CE:      e_opc_cmd = OP_CE;
            FOP_PP:      e_opc_cmd = OP_PP;
            FOP_RELEASE: e_opc_cmd = 8'h00;
            default:     e_opc_cmd = OP_READ;
        endcase
    end

    /* the next outbound byte, by stage; a read's payload drives the 0x00
     * dummy, exactly like the C driver's xfer(0x00) */
    reg  [7:0]  e_next_byte;
    always @* begin
        case (e_stage)
            3'd0:    e_next_byte = e_opc;
            3'd1:    e_next_byte = f_addr[23:16];
            3'd2:    e_next_byte = f_addr[15:8];
            3'd3:    e_next_byte = f_addr[7:0];
            default: e_next_byte = (f_op == FOP_PP) ? pbuf[f_bufidx + e_idx[7:0]]
                                                   : 8'h00;
        endcase
    end

    localparam [2:0] E_IDLE = 3'd0, E_BIT = 3'd1, E_CSHI = 3'd2, E_LOAD = 3'd3;

    reg  [31:0] cfg_word;
    reg         f_done_r;
    reg         f_bstb_r;
    reg  [7:0]  f_bout_r;

    always @(posedge clk) begin
        if (!resetn) begin
            e_st     <= E_IDLE;
            cfg_we   <= 4'b0000;
            f_done_r <= 1'b0;
            f_bstb_r <= 1'b0;
        end else begin
            cfg_we   <= 4'b0000;         /* default: no write this cycle */
            f_done_r <= 1'b0;
            f_bstb_r <= 1'b0;

            case (e_st)
                E_IDLE: if (f_start) begin
                    f_op     <= f_cmd_op;
                    f_addr   <= f_cmd_addr;
                    f_cnt    <= f_cmd_cnt;
                    f_bufidx <= f_cmd_bufidx;

                    if (f_cmd_op == FOP_RELEASE) begin
                        /* flash_release(): CFG_EN back on, dummy back to 8 --
                         * the one write that leaves spimemio's register as a
                         * plain reset would (spimemio.v's reset values). */
                        cfg_word <= 32'h8008_0000;
                        cfg_we   <= 4'b1111;
                        f_done_r <= 1'b1;
                    end else begin
                        /* CS assert: OE0, everything low. e_opc_cmd, not
                         * e_next_byte: f_op is latched this same edge, so
                         * the combinational opcode is still the previous
                         * op's at this moment. */
                        cfg_word <= 32'h0000_0100;
                        cfg_we   <= 4'b1111;
                        e_txbyte <= e_opc_cmd;
                        e_rxmode <= 1'b0;
                        e_bit    <= 3'd7;
                        e_ph     <= 2'd0;
                        e_stage  <= 3'd0;
                        e_idx    <= 22'd0;
                        e_st     <= E_BIT;
                    end
                end

                E_BIT: begin
                    case (e_ph)
                        2'd0: begin
                            /* CLK low, drive the current MSB */
                            cfg_word <= 32'h0000_0100 | {28'b0, e_txbyte[7]};
                            cfg_we   <= 4'b1111;
                            e_ph     <= 2'd1;
                        end
                        2'd1: begin
                            /* CLK high: the flash samples MOSI now */
                            cfg_word <= 32'h0000_0110 | {28'b0, e_txbyte[7]};
                            cfg_we   <= 4'b1111;
                            e_ph     <= 2'd2;
                        end
                        2'd2: begin
                            e_ph <= 2'd3;      /* settle; nothing driven */
                        end
                        default: begin
                            /* sample MISO, then advance the bit */
                            if (e_rxmode)
                                e_shin <= {e_shin[6:0], cfg_do[1]};
                            e_txbyte <= {e_txbyte[6:0], 1'b0};
                            if (e_bit == 3'd0) begin
                                /* byte boundary: CLK back low, ready for
                                 * the next byte (the C driver's trailing
                                 * store) */
                                cfg_word <= 32'h0000_0100;
                                cfg_we   <= 4'b1111;
                                e_bit    <= 3'd7;
                                if (e_rxmode) begin
                                    f_bstb_r <= 1'b1;
                                    f_bout_r <= {e_shin[6:0], cfg_do[1]};
                                end
                                /* pick the next byte, or finish the op --
                                 * every non-finishing path goes through
                                 * E_LOAD, which latches the new byte into
                                 * e_txbyte from e_next_byte: the shift
                                 * register has drained the old byte to
                                 * zero by now, so it must be reloaded per
                                 * byte or every byte after the opcode
                                 * would go out as 0x00 */
                                if (e_stage == 3'd4) begin
                                    e_idx <= e_idx + 22'd1;
                                    if (e_idx + 22'd1 == f_cnt)
                                        e_st <= E_CSHI;
                                    else
                                        e_st <= E_LOAD;
                                end else if (e_stage == 3'd3) begin
                                    if (e_has_pay) begin
                                        e_stage  <= 3'd4;
                                        e_idx    <= 22'd0;
                                        e_rxmode <= (f_op == FOP_PP) ? 1'b0 : 1'b1;
                                        e_st     <= E_LOAD;
                                    end else begin
                                        e_st <= E_CSHI;   /* SE: addr, no payload */
                                    end
                                end else if (e_stage == 3'd0) begin
                                    if (e_has_addr) begin
                                        e_stage <= 3'd1;
                                        e_st    <= E_LOAD;
                                    end else if (e_has_pay) begin
                                        e_stage  <= 3'd4;
                                        e_idx    <= 22'd0;
                                        e_rxmode <= (f_op == FOP_PP) ? 1'b0 : 1'b1;
                                        e_st     <= E_LOAD;
                                    end else begin
                                        e_st <= E_CSHI;   /* WREN/CE/INIT */
                                    end
                                end else begin
                                    e_stage <= e_stage + 3'd1;
                                    e_st    <= E_LOAD;
                                end
                            end else begin
                                e_bit <= e_bit - 3'd1;
                                e_ph  <= 2'd0;      /* back to the CLK-low phase */
                            end
                        end
                    endcase
                end

                E_LOAD: begin
                    /* the inter-byte gap: e_stage/e_idx have already been
                     * advanced at the boundary above, so e_next_byte now
                     * reads the byte that is about to go out */
                    e_txbyte <= e_next_byte;
                    e_ph     <= 2'd0;
                    e_st     <= E_BIT;
                end

                E_CSHI: begin
                    /* CS deassert: the command is complete */
                    cfg_word <= 32'h0000_0120;
                    cfg_we   <= 4'b1111;
                    f_done_r <= 1'b1;
                    e_st     <= E_IDLE;
                end

                default: e_st <= E_IDLE;
            endcase
        end
    end

    assign cfg_di  = cfg_word;
    assign f_busy  = (e_st != E_IDLE);
    assign f_done  = f_done_r;
    assign f_bstb  = f_bstb_r;
    assign f_bout  = f_bout_r;

    /* ---------------- the main FSM ------------------------------------------ */

    localparam [5:0]
        S_RESET      = 6'd0,
        S_INIT       = 6'd1,
        S_WINDOW     = 6'd2,
        S_DISPATCH   = 6'd3,
        S_TX_PUMP    = 6'd4,   /* drain rbuf[0..rlen) to the UART, then tx_ret */
        S_GATHER     = 6'd5,   /* gather gather_n bytes, latch, -> gather_ret */
        S_E_LEN_NEXT = 6'd6,   /* E: off gathered, set up len */
        S_W_LEN_NEXT = 6'd7,   /* W: off gathered, set up len (u16) */
        S_C_LEN_NEXT = 6'd8,   /* C: off gathered, set up len */
        S_I_WAIT     = 6'd9,
        S_E_CHK      = 6'd10,  /* range done, status op running for the BP bits */
        S_E_BP       = 6'd11,
        S_E_WREN     = 6'd12,
        S_E_SE       = 6'd13,
        S_E_WIP      = 6'd14,
        S_F_CHK      = 6'd15,
        S_F_BP       = 6'd16,
        S_F_CE       = 6'd17,
        S_F_WIP      = 6'd18,
        S_W_DATA     = 6'd19,  /* the W payload stream */
        S_W_CHK      = 6'd20,  /* len/range done, status op running */
        S_W_BP       = 6'd21,  /* BP + CRC compare, then the page loop */
        S_W_WREN     = 6'd22,
        S_W_PP       = 6'd23,
        S_W_WIP      = 6'd24,
        S_C_CHK      = 6'd25,
        S_C_STREAM   = 6'd26,
        S_G_MARGIN   = 6'd27,
        S_CANARY     = 6'd28,  /* shared by the window timeout and 'G' */
        S_NAK_DRAIN  = 6'd29,
        S_RELEASE    = 6'd30,
        S_RELEASE2   = 6'd31,
        S_DORMANT    = 6'd32;

    /* what a completed gather latches into */
    localparam [2:0]
        GD_E_OFF = 3'd0, GD_E_LEN = 3'd1, GD_F_MAG = 3'd2,
        GD_W_OFF = 3'd3, GD_W_LEN = 3'd4, GD_W_CRC = 3'd5,
        GD_C_OFF = 3'd6, GD_C_LEN = 3'd7;

    reg  [5:0]  state;
    reg  [5:0]  tx_ret;
    reg  [7:0]  rbuf [0:15];
    reg  [3:0]  rlen, ridx;
    reg  [31:0] facc;
    wire [31:0] facc_n = {facc[23:0], rx_byte};
    reg  [2:0]  fbyi;
    reg  [2:0]  gather_n, gather_dst;
    reg  [5:0]  gather_ret;
    reg  [31:0] f_idle;
    reg  [31:0] window_cnt;
    reg  [31:0] go_margin;
    reg  [31:0] drain_cnt;
    reg  [31:0] wip_budget;
    reg  [31:0] crc;
    reg  [31:0] crc_rx;
    reg  [23:0] jedec_shift;
    reg  [1:0]  jedec_cnt;
    reg  [31:0] off_reg, len_reg, magic_reg;
    reg  [31:0] sect_reg, last_reg;
    reg  [31:0] w_addr, w_rem, w_bufidx;
    reg  [31:0] data_cnt;                /* W payload bytes received */
    reg  [7:0]  sr;
    reg         wip_polling;             /* the data op is done, WIP is being polled */
    reg  [31:0] canary_shift;
    reg  [1:0]  canary_cnt;
    reg         c_stream_armed;
    reg         initb_done;
    reg         prog_mode;                /* "no app": the blinking programmer */

    /* the W page loop's chunk: 256 - (addr & 0xFF), clamped to the rest --
     * boot.c's page split, never crossing a 256 B page */
    wire [31:0] w_chunk_raw = 32'd256 - (w_addr & 32'h0000_00FF);
    wire [31:0] w_chunk     = (w_chunk_raw > w_rem) ? w_rem : w_chunk_raw;

    always @(posedge clk) begin
        if (!resetn) begin
            state          <= S_RESET;
            boot_active    <= 1'b1;
            cpu_release    <= 1'b0;
            boot_flag      <= 1'b0;
            boot_entry     <= 32'b0;
            prog_mode      <= 1'b0;
            initb_done     <= 1'b0;
            f_start_r      <= 1'b0;
            sync_win       <= 32'b0;
            fbyi           <= 3'd0;
            f_idle         <= 32'd0;
            jedec_cnt      <= 2'd0;
            canary_cnt     <= 2'd0;
            window_cnt     <= 32'd0;
            ridx           <= 4'd0;
            rlen           <= 4'd0;
            data_cnt       <= 32'd0;
            c_stream_armed <= 1'b0;
            wip_polling    <= 1'b0;
        end else begin
            /* the rolling sync window sees every consumed byte */
            if (rx_stb)
                sync_win <= sync_next;

            /* one-cycle strobes; the reply-pump index rides the strobe */
            f_start_r <= 1'b0;
            if (tx_stb)
                ridx <= ridx + 4'd1;

            case (state)
                /* ---------------- power-on ---------------- */
                S_RESET: begin
                    f_cmd_op   <= FOP_INIT_A;
                    f_cmd_addr <= 24'b0;
                    f_cmd_cnt  <= 22'd0;
                    f_start_r  <= 1'b1;
                    state      <= S_INIT;
                end

                S_INIT: if (f_done) begin
                    if (!initb_done) begin
                        initb_done <= 1'b1;
                        f_cmd_op   <= FOP_INIT_B;
                        f_start_r  <= 1'b1;
                    end else begin
                        window_cnt <= 32'd0;
                        state      <= S_WINDOW;
                    end
                end

                /* ---------------- the 2 s window ---------------- */
                S_WINDOW: begin
                    if (sync_hit) begin
                        rbuf[0] <= ACK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_DISPATCH;
                        state   <= S_TX_PUMP;
                    end else if (window_cnt == BOOT_WINDOW_CYCLES) begin
                        f_cmd_op     <= FOP_READ;
                        f_cmd_addr   <= CANARY_PHYS[23:0];
                        f_cmd_cnt    <= 22'd4;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        canary_cnt   <= 2'd0;
                        canary_shift <= 32'b0;
                        state        <= S_CANARY;
                    end else begin
                        window_cnt <= window_cnt + 32'd1;
                    end
                end

                /* ---------------- the command loop ---------------- */
                S_DISPATCH: begin
                    if (sync_hit) begin
                        rbuf[0] <= ACK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_DISPATCH;
                        state   <= S_TX_PUMP;
                    end else if (rx_stb) begin
                        case (rx_byte)
                            "I": begin
                                f_cmd_op     <= FOP_JEDEC;
                                f_cmd_addr   <= 24'b0;
                                f_cmd_cnt    <= 22'd3;
                                f_cmd_bufidx <= 8'd0;
                                f_start_r    <= 1'b1;
                                jedec_cnt    <= 2'd0;
                                jedec_shift  <= 24'b0;
                                state        <= S_I_WAIT;
                            end
                            "E": begin
                                facc       <= 32'b0;
                                fbyi       <= 3'd0;
                                f_idle     <= 32'd0;
                                gather_n   <= 3'd4;
                                gather_dst <= GD_E_OFF;
                                gather_ret <= S_E_LEN_NEXT;
                                state      <= S_GATHER;
                            end
                            "F": begin
                                facc       <= 32'b0;
                                fbyi       <= 3'd0;
                                f_idle     <= 32'd0;
                                gather_n   <= 3'd4;
                                gather_dst <= GD_F_MAG;
                                gather_ret <= S_F_CHK;
                                state      <= S_GATHER;
                            end
                            "W": begin
                                facc       <= 32'b0;
                                fbyi       <= 3'd0;
                                f_idle     <= 32'd0;
                                gather_n   <= 3'd4;
                                gather_dst <= GD_W_OFF;
                                gather_ret <= S_W_LEN_NEXT;
                                crc        <= 32'hFFFFFFFF;
                                data_cnt   <= 32'd0;
                                state      <= S_GATHER;
                            end
                            "C": begin
                                facc       <= 32'b0;
                                fbyi       <= 3'd0;
                                f_idle     <= 32'd0;
                                gather_n   <= 3'd4;
                                gather_dst <= GD_C_OFF;
                                gather_ret <= S_C_LEN_NEXT;
                                state      <= S_GATHER;
                            end
                            "G": begin
                                rbuf[0]   <= ACK;
                                rlen      <= 4'd1;
                                ridx      <= 4'd0;
                                tx_ret    <= S_G_MARGIN;
                                go_margin <= 32'd0;
                                state     <= S_TX_PUMP;
                            end
                            default: ;  /* not a command: silently ignored */
                        endcase
                    end
                end

                /* ---------------- the reply pump ---------------- */
                S_TX_PUMP: begin
                    if (ridx == rlen) begin
                        /* a NAK's drain must start counting from zero: the
                         * counter holds the previous drain's expired value,
                         * and the exit below would trip on its very first
                         * cycle -- swallowing nothing -- if it were not
                         * reset here */
                        if (tx_ret == S_NAK_DRAIN)
                            drain_cnt <= 32'd0;
                        state <= tx_ret;
                    end
                    /* the strobe wire below hands the bytes to the engine */
                end

                /* ---------------- byte gathering with the 20 ms watchdog ---- */
                S_GATHER: begin
                    if (rx_stb) begin
                        f_idle <= 32'd0;
                        if (fbyi == gather_n - 3'd1) begin
                            fbyi <= 3'd0;
                            case (gather_dst)
                                GD_E_OFF, GD_W_OFF, GD_C_OFF:
                                    off_reg <= bswap(facc_n);
                                GD_E_LEN, GD_C_LEN:
                                    len_reg <= bswap(facc_n);
                                GD_F_MAG:
                                    magic_reg <= bswap(facc_n);
                                GD_W_LEN:
                                    /* u16, little-endian: first byte is the low one */
                                    len_reg <= {16'b0, facc_n[7:0], facc_n[15:8]};
                                default: /* GD_W_CRC */
                                    crc_rx <= bswap(facc_n);
                            endcase
                            state <= gather_ret;
                        end else begin
                            fbyi <= fbyi + 3'd1;
                            facc <= facc_n;
                        end
                    end else if (f_idle == FRAME_IDLE_CYCLES) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        f_idle <= f_idle + 32'd1;
                    end
                end

                /* chained field setups */
                S_E_LEN_NEXT: begin
                    facc       <= 32'b0;
                    fbyi       <= 3'd0;
                    f_idle     <= 32'd0;
                    gather_n   <= 3'd4;
                    gather_dst <= GD_E_LEN;
                    gather_ret <= S_E_CHK;
                    state      <= S_GATHER;
                end

                S_W_LEN_NEXT: begin
                    facc       <= 32'b0;
                    fbyi       <= 3'd0;
                    f_idle     <= 32'd0;
                    gather_n   <= 3'd2;
                    gather_dst <= GD_W_LEN;
                    gather_ret <= S_W_DATA;
                    state      <= S_GATHER;
                end

                S_C_LEN_NEXT: begin
                    facc       <= 32'b0;
                    fbyi       <= 3'd0;
                    f_idle     <= 32'd0;
                    gather_n   <= 3'd4;
                    gather_dst <= GD_C_LEN;
                    gather_ret <= S_C_CHK;
                    state      <= S_GATHER;
                end

                /* ---------------- 'I' ---------------- */
                S_I_WAIT: begin
                    if (f_bstb) begin
                        jedec_shift <= {jedec_shift[15:0], f_bout};
                        jedec_cnt   <= jedec_cnt + 2'd1;
                    end
                    if (f_done) begin
                        rbuf[0]  <= ACK;
                        rbuf[1]  <= jedec_shift[23:16];  /* u32 jedec, little-endian: */
                        rbuf[2]  <= jedec_shift[15:8];    /* first id byte first       */
                        rbuf[3]  <= jedec_shift[7:0];
                        rbuf[4]  <= 8'h00;
                        rbuf[5]  <= 8'h00;  rbuf[6]  <= 8'h00;   /* u32 base 0x00200000 */
                        rbuf[7]  <= 8'h20;  rbuf[8]  <= 8'h00;
                        rbuf[9]  <= 8'h00;  rbuf[10] <= 8'h00;   /* u32 size 0x00200000 */
                        rbuf[11] <= 8'h20;  rbuf[12] <= 8'h00;
                        rbuf[13] <= PROTOCOL_VER;
                        rlen     <= 4'd14;
                        ridx     <= 4'd0;
                        tx_ret   <= S_DISPATCH;
                        state    <= S_TX_PUMP;
                    end
                end

                /* ---------------- 'E' ---------------- */
                S_E_CHK: begin
                    /* the range first, boot.c's overflow-safe form; then the
                     * status op for the BP bits */
                    if (len_reg > APP_SIZE || off_reg > APP_SIZE - len_reg) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        f_cmd_op     <= FOP_STATUS;
                        f_cmd_addr   <= 24'b0;
                        f_cmd_cnt    <= 22'd1;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        state        <= S_E_BP;
                    end
                end

                S_E_BP: begin
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        if (sr[5:2] != 4'b0) begin
                            rbuf[0] <= NAK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_NAK_DRAIN;
                            state   <= S_TX_PUMP;
                        end else if (len_reg == 32'd0) begin
                            /* len 0: nothing to erase, still an ACK */
                            rbuf[0] <= ACK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_DISPATCH;
                            state   <= S_TX_PUMP;
                        end else begin
                            sect_reg <= off_reg & 32'hFFFF_F000;
                            last_reg <= (off_reg + len_reg - 32'd1) & 32'hFFFF_F000;
                            state    <= S_E_WREN;
                        end
                    end
                end

                S_E_WREN: begin
                    f_cmd_op     <= FOP_WREN;
                    f_cmd_addr   <= 24'b0;
                    f_cmd_cnt    <= 22'd0;
                    f_cmd_bufidx <= 8'd0;
                    f_start_r    <= 1'b1;
                    state        <= S_E_SE;
                end

                S_E_SE: begin
                    /* the sector-erase op: only once the WREN above has
                     * completed -- the engine is single-op, and a start
                     * strobe while it is busy would be silently dropped */
                    if (f_done) begin
                        f_cmd_op     <= FOP_SE;
                        f_cmd_addr   <= FLASH_BASE[23:0] + sect_reg[23:0];
                        f_cmd_cnt    <= 22'd0;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        wip_budget   <= 32'd0;
                        wip_polling  <= 1'b0;
                        state        <= S_E_WIP;
                    end
                end

                S_E_WIP: begin
                    wip_budget <= wip_budget + 32'd1;
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        if (!wip_polling) begin
                            /* the sector erase itself finished: start
                             * polling WIP, like the C driver's
                             * flash_wait_wip() -- the part is still busy
                             * and ignores commands until SR[0] clears */
                            wip_polling <= 1'b1;
                            f_cmd_op     <= FOP_STATUS;
                            f_cmd_addr   <= 24'b0;
                            f_cmd_cnt    <= 22'd1;
                            f_cmd_bufidx <= 8'd0;
                            f_start_r    <= 1'b1;
                        end else if (sr[0]) begin
                            /* still writing: keep polling, bounded like the
                             * C driver's deadline, so a stuck part NAKs
                             * instead of wedging the board */
                            if (wip_budget >= WIP_BUDGET_CYCLES) begin
                                rbuf[0] <= NAK;
                                rlen    <= 4'd1;
                                ridx    <= 4'd0;
                                tx_ret  <= S_NAK_DRAIN;
                                state   <= S_TX_PUMP;
                            end else begin
                                f_cmd_op     <= FOP_STATUS;
                                f_cmd_addr   <= 24'b0;
                                f_cmd_cnt    <= 22'd1;
                                f_cmd_bufidx <= 8'd0;
                                f_start_r    <= 1'b1;
                            end
                        end else if (sect_reg == last_reg) begin
                            rbuf[0] <= ACK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_DISPATCH;
                            state   <= S_TX_PUMP;
                        end else begin
                            sect_reg <= sect_reg + 32'h1000;
                            state    <= S_E_WREN;
                        end
                    end
                end

                /* ---------------- 'F' ---------------- */
                S_F_CHK: begin
                    if (magic_reg != ERASE_ALL_MAGIC) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        f_cmd_op     <= FOP_STATUS;
                        f_cmd_addr   <= 24'b0;
                        f_cmd_cnt    <= 22'd1;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        state        <= S_F_BP;
                    end
                end

                S_F_BP: begin
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        if (sr[5:2] != 4'b0) begin
                            rbuf[0] <= NAK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_NAK_DRAIN;
                            state   <= S_TX_PUMP;
                        end else begin
                            f_cmd_op     <= FOP_WREN;
                            f_cmd_addr   <= 24'b0;
                            f_cmd_cnt    <= 22'd0;
                            f_cmd_bufidx <= 8'd0;
                            f_start_r    <= 1'b1;
                            state        <= S_F_CE;
                        end
                    end
                end

                S_F_CE: begin
                    /* the chip erase: only once the WREN above completed
                     * (the engine is single-op; a busy start is dropped) */
                    if (f_done) begin
                        f_cmd_op     <= FOP_CE;
                        f_cmd_addr   <= 24'b0;
                        f_cmd_cnt    <= 22'd0;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        wip_budget   <= 32'd0;
                        wip_polling  <= 1'b0;
                        state        <= S_F_WIP;
                    end
                end

                S_F_WIP: begin
                    wip_budget <= wip_budget + 32'd1;
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        if (!wip_polling) begin
                            /* the chip erase finished: poll WIP first */
                            wip_polling <= 1'b1;
                            f_cmd_op     <= FOP_STATUS;
                            f_cmd_addr   <= 24'b0;
                            f_cmd_cnt    <= 22'd1;
                            f_cmd_bufidx <= 8'd0;
                            f_start_r    <= 1'b1;
                        end else if (sr[0]) begin
                            if (wip_budget >= WIP_BUDGET_CYCLES) begin
                                rbuf[0] <= NAK;
                                rlen    <= 4'd1;
                                ridx    <= 4'd0;
                                tx_ret  <= S_NAK_DRAIN;
                                state   <= S_TX_PUMP;
                            end else begin
                                f_cmd_op     <= FOP_STATUS;
                                f_cmd_addr   <= 24'b0;
                                f_cmd_cnt    <= 22'd1;
                                f_cmd_bufidx <= 8'd0;
                                f_start_r    <= 1'b1;
                            end
                        end else begin
                            rbuf[0] <= ACK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_DISPATCH;
                            state   <= S_TX_PUMP;
                        end
                    end
                end

                /* ---------------- 'W': payload, checks, page loop ---------- */
                S_W_DATA: begin
                    if (rx_stb) begin
                        f_idle <= 32'd0;
                        /* drain exactly len bytes; only the first 256 land in
                         * the buffer -- the range check below NAKs anything
                         * longer, keeping the trailing CRC aligned on the
                         * wire exactly as boot.c does */
                        if (data_cnt < 32'd256)
                            pbuf[data_cnt[7:0]] <= rx_byte;
                        crc <= crc32_step(crc, rx_byte);
                        data_cnt <= data_cnt + 32'd1;
                        if (data_cnt + 32'd1 == len_reg) begin
                            facc       <= 32'b0;
                            fbyi       <= 3'd0;
                            f_idle     <= 32'd0;
                            gather_n   <= 3'd4;
                            gather_dst <= GD_W_CRC;
                            gather_ret <= S_W_CHK;
                            state      <= S_GATHER;
                        end
                    end else if (f_idle == FRAME_IDLE_CYCLES) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        f_idle <= f_idle + 32'd1;
                    end
                end

                S_W_CHK: begin
                    /* len 1..256 and the range, boot.c's order */
                    if (len_reg == 32'd0 || len_reg > 32'd256 ||
                        off_reg > APP_SIZE || len_reg > APP_SIZE - off_reg) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        f_cmd_op     <= FOP_STATUS;
                        f_cmd_addr   <= 24'b0;
                        f_cmd_cnt    <= 22'd1;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        state        <= S_W_BP;
                    end
                end

                S_W_BP: begin
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        /* crc is the running register: finalize it (crc32_buf
                         * returns crc ^ 0xFFFFFFFF) before comparing */
                        if (sr[5:2] != 4'b0 ||
                            (crc ^ 32'hFFFFFFFF) != crc_rx) begin
                            rbuf[0] <= NAK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_NAK_DRAIN;
                            state   <= S_TX_PUMP;
                        end else begin
                            w_addr   <= FLASH_BASE + off_reg;
                            w_rem    <= len_reg;
                            w_bufidx <= 32'd0;
                            state    <= S_W_WREN;
                        end
                    end
                end

                S_W_WREN: begin
                    f_cmd_op     <= FOP_WREN;
                    f_cmd_addr   <= 24'b0;
                    f_cmd_cnt    <= 22'd0;
                    f_cmd_bufidx <= 8'd0;
                    f_start_r    <= 1'b1;
                    state        <= S_W_PP;
                end

                S_W_PP: begin
                    /* the page program: only once the WREN above completed
                     * (the engine is single-op; a busy start is dropped) */
                    if (f_done) begin
                        f_cmd_op     <= FOP_PP;
                        f_cmd_addr   <= w_addr[23:0];
                        f_cmd_cnt    <= w_chunk[21:0];
                        f_cmd_bufidx <= w_bufidx[7:0];
                        f_start_r    <= 1'b1;
                        wip_budget   <= 32'd0;
                        wip_polling  <= 1'b0;
                        state        <= S_W_WIP;
                    end
                end

                S_W_WIP: begin
                    wip_budget <= wip_budget + 32'd1;
                    if (f_bstb)
                        sr <= f_bout;
                    if (f_done) begin
                        if (!wip_polling) begin
                            /* the page program finished: poll WIP first */
                            wip_polling <= 1'b1;
                            f_cmd_op     <= FOP_STATUS;
                            f_cmd_addr   <= 24'b0;
                            f_cmd_cnt    <= 22'd1;
                            f_cmd_bufidx <= 8'd0;
                            f_start_r    <= 1'b1;
                        end else if (sr[0]) begin
                            if (wip_budget >= WIP_BUDGET_CYCLES) begin
                                rbuf[0] <= NAK;
                                rlen    <= 4'd1;
                                ridx    <= 4'd0;
                                tx_ret  <= S_NAK_DRAIN;
                                state   <= S_TX_PUMP;
                            end else begin
                                f_cmd_op     <= FOP_STATUS;
                                f_cmd_addr   <= 24'b0;
                                f_cmd_cnt    <= 22'd1;
                                f_cmd_bufidx <= 8'd0;
                                f_start_r    <= 1'b1;
                            end
                        end else if (w_rem == w_chunk) begin
                            rbuf[0] <= ACK;
                            rlen    <= 4'd1;
                            ridx    <= 4'd0;
                            tx_ret  <= S_DISPATCH;
                            state   <= S_TX_PUMP;
                        end else begin
                            w_addr   <= w_addr   + w_chunk;
                            w_bufidx <= w_bufidx + w_chunk;
                            w_rem    <= w_rem    - w_chunk;
                            state    <= S_W_WREN;
                        end
                    end
                end

                /* ---------------- 'C' ---------------- */
                S_C_CHK: begin
                    if (len_reg > APP_SIZE || off_reg > APP_SIZE - len_reg) begin
                        rbuf[0] <= NAK;
                        rlen    <= 4'd1;
                        ridx    <= 4'd0;
                        tx_ret  <= S_NAK_DRAIN;
                        state   <= S_TX_PUMP;
                    end else begin
                        /* the ACK first, then the stream -- boot.c's order */
                        rbuf[0]         <= ACK;
                        rlen            <= 4'd1;
                        ridx            <= 4'd0;
                        tx_ret          <= S_C_STREAM;
                        c_stream_armed  <= 1'b1;
                        state           <= S_TX_PUMP;
                    end
                end

                S_C_STREAM: begin
                    if (c_stream_armed) begin
                        /* entered from the pump: arm the read now, so no
                         * stream byte can be missed while the ACK drains */
                        c_stream_armed <= 1'b0;
                        f_cmd_op     <= FOP_READ;
                        f_cmd_addr   <= FLASH_BASE[23:0] + off_reg[23:0];
                        f_cmd_cnt    <= len_reg[21:0];
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        crc          <= 32'hFFFFFFFF;
                    end else if (f_bstb) begin
                        crc <= crc32_step(crc, f_bout);
                    end
                    if (f_done) begin
                        rbuf[0]  <= crc[7:0]   ^ 8'hFF;   /* u32 crc, LE */
                        rbuf[1]  <= crc[15:8]  ^ 8'hFF;
                        rbuf[2]  <= crc[23:16] ^ 8'hFF;
                        rbuf[3]  <= crc[31:24] ^ 8'hFF;
                        rlen     <= 4'd4;
                        ridx     <= 4'd0;
                        tx_ret   <= S_DISPATCH;
                        state    <= S_TX_PUMP;
                    end
                end

                /* ---------------- 'G' and the window-timeout canary -------- */
                S_G_MARGIN: begin
                    if (go_margin == GO_MARGIN_CYCLES) begin
                        f_cmd_op     <= FOP_READ;
                        f_cmd_addr   <= CANARY_PHYS[23:0];
                        f_cmd_cnt    <= 22'd4;
                        f_cmd_bufidx <= 8'd0;
                        f_start_r    <= 1'b1;
                        canary_cnt   <= 2'd0;
                        canary_shift <= 32'b0;
                        state        <= S_CANARY;
                    end else begin
                        go_margin <= go_margin + 32'd1;
                    end
                end

                S_CANARY: begin
                    if (f_bstb) begin
                        canary_shift <= {canary_shift[23:0], f_bout};
                        canary_cnt   <= canary_cnt + 2'd1;
                    end
                    if (f_done) begin
                        if (canary_shift == 32'hFFFFFFFF) begin
                            /* erased: the blinking programmer, exactly
                             * boot.c's command_loop(1) -- the core is NOT
                             * released into erased flash */
                            prog_mode <= 1'b1;
                            state     <= S_DISPATCH;
                        end else begin
                            state <= S_RELEASE;
                        end
                    end
                end

                /* ---------------- NAK + the 20 ms drain ---------------- */
                S_NAK_DRAIN: begin
                    if (rx_stb) begin
                        drain_cnt <= 32'd0;
                    end else if (drain_cnt == FRAME_IDLE_CYCLES) begin
                        state <= S_DISPATCH;
                    end else begin
                        drain_cnt <= drain_cnt + 32'd1;
                    end
                end

                /* ---------------- the release ---------------- */
                S_RELEASE: begin
                    /* flash_release(): restore spimemio's config register to
                     * its reset semantics, so the app's first window fetch
                     * meets the controller in its normal state. The engine
                     * owns every cfg write, so this goes through it. */
                    f_cmd_op   <= FOP_RELEASE;
                    f_start_r  <= 1'b1;
                    boot_entry <= APP_ENTRY;      /* entry first... */
                    state      <= S_RELEASE2;
                end

                S_RELEASE2: begin
                    /* wait for the release write to LAND before dropping
                     * boot_active: the write registers one cycle after the
                     * engine strobes it, and the cfgreg mux in soc.v
                     * follows boot_active -- dropping it early would gate
                     * the strobe off and leave spimemio in bitbang mode,
                     * stalling the app's very first cache miss forever */
                    if (f_done) begin
                        boot_flag   <= 1'b1;      /* ...then the flag */
                        cpu_release <= 1'b1;
                        boot_active <= 1'b0;
                        state       <= S_DORMANT;
                    end
                end

                /* ---------------- dormant ---------------- */
                S_DORMANT: ;   /* the muxes are back with the CPUs; done */

                default: state <= S_DISPATCH;
            endcase
        end
    end

    /* the TX strobe: presented exactly when the pump has a byte left and
     * the engine is free -- one cycle each, latched above */
    assign tx_stb  = (state == S_TX_PUMP) && (ridx != rlen) && !tx_busy;
    assign tx_data = rbuf[ridx];

    /* ---------------- the blink and the LED pattern ---------------- */

    reg  [31:0] blink_cnt;
    reg         blink_tgl;

    always @(posedge clk) begin
        if (!resetn) begin
            blink_cnt <= 32'd0;
            blink_tgl <= 1'b0;
        end else if (prog_mode) begin
            if (blink_cnt == 32'd12_500_000) begin   /* 0.25 s at 50 MHz */
                blink_cnt <= 32'd0;
                blink_tgl <= ~blink_tgl;
            end else begin
                blink_cnt <= blink_cnt + 32'd1;
            end
        end else begin
            blink_cnt <= 32'd0;
        end
    end

    always @* begin
        /* LD14: solid through the window and a sync'd session, toggling
         * once the decision is "no app". Everything else dark, like the
         * bootloader's own use of the LED block. */
        boot_leds = prog_mode ? (blink_tgl ? 16'h4000 : 16'h0000) : 16'h4000;
    end

endmodule

`default_nettype wire
