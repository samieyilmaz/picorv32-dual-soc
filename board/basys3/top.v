/* Basys 3 board top level.
 *
 * Clocking, reset, and the three Artix-7 primitives the flash interface needs:
 * MMCME2_BASE (100 -> 50 MHz), STARTUPE2 (the ONLY route to the CCLK pin on
 * 7-series -- it cannot be placed as ordinary I/O), and four IOBUFs for the
 * bidirectional QSPI data lines.
 */

`default_nettype none

module top #(
    parameter BOOTROM_INIT = ""         /* rtl/soc/bootrom.v $readmemh image; the
                                         * trampoline (fw/boot/trampoline.S) -- see
                                         * docs/boot-fsm-design.md */
) (
    input  wire        clk100,          /* W5, 100 MHz oscillator */
    input  wire        btnC,            /* U18, reset */

    input  wire [15:0] sw,              /* V17 V16 W16 W17 W15 V15 W14 W13
                                          * V2  T3  T2  R3  W2  U1  T1  R2 */
    input  wire        btnU,            /* T18 */
    input  wire        btnL,            /* W19 */
    input  wire        btnR,            /* T17 */
    input  wire        btnD,            /* U17 */

    output wire [15:0] led,             /* LD0..LD15 */

    output wire [ 7:0] seg_n,           /* CA CB CC CD CE CF CG DP, active low */
    output wire [ 3:0] an_n,            /* AN0..AN3, active low, bit 0 = rightmost digit */

    output wire        RsTx,            /* A18 */
    input  wire        RsRx,            /* B18 */

    /* SPI master (rtl/spi/spi_master.v), Pmod JA bottom row: pin1 CS, pin2
     * MOSI, pin3 MISO, pin4 SCK (Digilent Pmod SPI / Type 2A pinout). */
    output wire        spi_sck,
    output wire        spi_mosi,
    input  wire        spi_miso,
    output wire        spi_cs_n,

    /* SPI master #2 (rtl/spi/spi_master.v), a second independent instance on
     * Pmod JB, same pinout convention as SPI above: bottom row pin1 CS,
     * pin2 MOSI, pin3 MISO, pin4 SCK. */
    output wire        spi1_sck,
    output wire        spi1_mosi,
    input  wire        spi1_miso,
    output wire        spi1_cs_n,

    /* GPIO (rtl/gpio/gpio.v), a 2-bit instance for Pmod JA's
     * display: plain GPIO riding on JA's pins 7/8, not part of the SPI
     * protocol itself. */
    output wire        ja_gpio_dc,
    output wire        ja_gpio_rst,

    /* I2C master (rtl/i2c/i2c_master.v), Pmod JB top row: pin7 SCL, pin8 SDA.
     * True open-drain, so these are plain bidirectional pads -- no IOBUF
     * primitive needed (unlike the QSPI lines below, which go through
     * spimemio's own oe/do/di split); a continuous tri-state assign is
     * enough and is what the tri-state block below does. */
    inout  wire        i2c_scl,
    inout  wire        i2c_sda,


    inout  wire [3:0]  QspiDB,          /* D18 D19 G18 F18 */
    output wire        QspiCSn          /* K19 */
);

    /* ---------------- clocking ---------------- */

    /* 100 MHz -> VCO 1000 MHz -> 50 MHz.
     *
     * 50 MHz is not arbitrary: spimemio toggles SCK once per system clock, so
     * SCK = clk/2 = 25 MHz. The Basys 3 flash caps the plain 0x03 READ opcode
     * at 40 MHz, so a 100 MHz system clock would drive it out of spec. */
    wire clk_fb, clk_fb_bufg, clk_raw, clk, mmcm_locked;

    MMCME2_BASE #(
        .CLKIN1_PERIOD    (10.000),     /* 100 MHz in  */
        .DIVCLK_DIVIDE    (1),
        .CLKFBOUT_MULT_F  (10.000),     /* VCO 1000 MHz */
        .CLKOUT0_DIVIDE_F (20.000),     /* 50 MHz out  */
        .STARTUP_WAIT     ("FALSE")
    ) mmcm (
        .CLKIN1   (clk100),
        .CLKFBIN  (clk_fb_bufg),
        .CLKFBOUT (clk_fb),
        .CLKOUT0  (clk_raw),
        .LOCKED   (mmcm_locked),
        .PWRDWN   (1'b0),
        .RST      (1'b0)
    );

    BUFG bufg_fb  (.I(clk_fb),  .O(clk_fb_bufg));
    BUFG bufg_sys (.I(clk_raw), .O(clk));

    /* ---------------- reset ---------------- */

    /* btnC is asynchronous; synchronise it, then hold the core in reset for
     * 1024 cycles after the MMCM locks so the clock is stable before the CPU
     * starts fetching over SPI. */
    (* ASYNC_REG = "TRUE" *) reg [1:0] btn_sync = 2'b00;
    (* ASYNC_REG = "TRUE" *) reg [1:0] lock_sync = 2'b00;

    always @(posedge clk) begin
        btn_sync  <= {btn_sync[0],  btnC};
        lock_sync <= {lock_sync[0], mmcm_locked};
    end

    reg [9:0] rst_cnt = 10'd0;
    reg       resetn  = 1'b0;

    always @(posedge clk) begin
        if (!lock_sync[1] || btn_sync[1]) begin
            rst_cnt <= 10'd0;
            resetn  <= 1'b0;
        end else if (!rst_cnt[9]) begin
            rst_cnt <= rst_cnt + 1'b1;
        end else begin
            resetn  <= 1'b1;
        end
    end

    /* ---------------- SoC ---------------- */

    wire        trap;
    wire [15:0] soc_leds;
    wire [ 7:0] soc_seg_n;
    wire [ 3:0] soc_an_n;

    wire flash_csb, flash_clk;
    wire flash_io0_oe, flash_io1_oe, flash_io2_oe, flash_io3_oe;
    wire flash_io0_do, flash_io1_do, flash_io2_do, flash_io3_do;
    wire flash_io0_di, flash_io1_di, flash_io2_di, flash_io3_di;

    wire i2c_scl_oe, i2c_sda_oe, i2c_sda_i;

    soc #(
        .BOOTROM_INIT (BOOTROM_INIT)
    ) soc_i (
        .clk    (clk),
        .resetn (resetn),
        .trap   (trap),
        .leds   (soc_leds),
        .seg_n  (soc_seg_n),
        .an_n   (soc_an_n),
        .sw     (sw),
        .btn    ({btnD, btnR, btnL, btnU}),
        .ser_tx (RsTx),
        .ser_rx (RsRx),

        .spi_sck  (spi_sck),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .spi_cs_n (spi_cs_n),

        .spi1_sck  (spi1_sck),
        .spi1_mosi (spi1_mosi),
        .spi1_miso (spi1_miso),
        .spi1_cs_n (spi1_cs_n),

        .ja_gpio_dc  (ja_gpio_dc),
        .ja_gpio_rst (ja_gpio_rst),

        .i2c_scl_oe (i2c_scl_oe),
        .i2c_sda_oe (i2c_sda_oe),
        .i2c_sda_i  (i2c_sda_i),

        .flash_csb    (flash_csb),
        .flash_clk    (flash_clk),
        .flash_io0_oe (flash_io0_oe), .flash_io1_oe (flash_io1_oe),
        .flash_io2_oe (flash_io2_oe), .flash_io3_oe (flash_io3_oe),
        .flash_io0_do (flash_io0_do), .flash_io1_do (flash_io1_do),
        .flash_io2_do (flash_io2_do), .flash_io3_do (flash_io3_do),
        .flash_io0_di (flash_io0_di), .flash_io1_di (flash_io1_di),
        .flash_io2_di (flash_io2_di), .flash_io3_di (flash_io3_di)
    );

    /* CATCH_MISALIGN/CATCH_ILLINSN are enabled, and a trap simply halts the
     * core -- which is indistinguishable from a hang unless it is visible. */
    assign led = {soc_leds[15] | trap, soc_leds[14:0]};

    /* 4-digit 7-segment display: the scan lives in rtl/seg7/seg7.v inside the
     * SoC, so the pads are a straight feed of its registered outputs. */
    assign seg_n = soc_seg_n;
    assign an_n  = soc_an_n;

    /* ---------------- I2C pads ---------------- */

    /* True open-drain: drive low when *_oe is set, release (high-Z, the
     * external pull-up takes it high) otherwise. i2c_sda is also read
     * back continuously for both byte reads and ACK/NACK sampling. */
    assign i2c_scl = i2c_scl_oe ? 1'b0 : 1'bz;
    assign i2c_sda = i2c_sda_oe ? 1'b0 : 1'bz;
    assign i2c_sda_i = i2c_sda;

    /* ---------------- flash pads ---------------- */

    assign QspiCSn = flash_csb;

    /* CCLK is not a placeable pin on 7-series; the user clock has to be routed
     * out through the configuration path. This is also the main bring-up risk:
     * SCK arrives at the device skewed relative to CS/DQ, which come straight
     * from ordinary IOBs. */
    STARTUPE2 #(
        .PROG_USR      ("FALSE"),
        .SIM_CCLK_FREQ (0.0)
    ) startupe2_i (
        .CFGCLK    (),
        .CFGMCLK   (),
        .EOS       (),
        .PREQ      (),
        .CLK       (1'b0),
        .GSR       (1'b0),
        .GTS       (1'b0),
        .KEYCLEARB (1'b0),
        .PACK      (1'b0),
        .USRCCLKO  (flash_clk),
        .USRCCLKTS (1'b0),
        .USRDONEO  (1'b1),
        .USRDONETS (1'b1)
    );

    IOBUF iobuf_dq0 (.O(flash_io0_di), .IO(QspiDB[0]), .I(flash_io0_do), .T(~flash_io0_oe));
    IOBUF iobuf_dq1 (.O(flash_io1_di), .IO(QspiDB[1]), .I(flash_io1_do), .T(~flash_io1_oe));
    IOBUF iobuf_dq2 (.O(flash_io2_di), .IO(QspiDB[2]), .I(flash_io2_do), .T(~flash_io2_oe));
    IOBUF iobuf_dq3 (.O(flash_io3_di), .IO(QspiDB[3]), .I(flash_io3_do), .T(~flash_io3_oe));

endmodule

`default_nettype wire
