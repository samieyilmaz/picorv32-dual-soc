/* Behavioral SD card in SPI mode, for sim/soc/tb_dual.v's mode 4 (the DMA test,
 * fw/dualcore/dma_test.c): the real fw/devices/sdspi/sdspi.c driver runs
 * on the real SoC (CPU, flash cache, rtl/spi/spi_master.v's FIFO/burst path, the DMA
 * engine) and talks to this over SPI1 -- sdspi_init(), a raw CMD17, a block moved
 * by a DMA channel and the same block read again by the CPU.
 *
 * It is a port of the software card in sim/sdcard/sdspi_host_test.c, which already
 * encodes what the driver relies on (init sequence, CMD17/CMD18/CMD12, the
 * data token, the stream that may stay open with CS toggling around it) --
 * wrapped in a bit-level SPI slave (mode 0) so the hardware's real timing
 * reaches it. Reads only: CMD24 and anything else unknown answer R1=0x05
 * (illegal command), which the driver treats as an I/O error.
 *
 * Why a card at the SoC level at all. The host test runs sdspi.c against a mock
 * SPI HAL, so it cannot see how the driver and the SPI block behave together with
 * a CPU that stalls (a flash cache miss costs hundreds of clocks while the engine
 * clocks a byte every 16): that is what once broke on the board, an RX FIFO that
 * overflowed and a block read that hung. (The image that exercised it, together
 * with the card-to-display stream, was removed; the host test and
 * sim/spi/tb_spi_stress.v cover the driver's sequencing and the FIFO's backpressure.)
 *
 * Byte-level state machine, bit-level wrapper:
 *   - the 8th rising SCK edge completes a byte: card_byte() consumes it and
 *     loads the byte to shift out NEXT, from the state as it stands (a real
 *     card cannot answer a byte with something that depends on that byte);
 *   - MISO is txb[7-bitn], stable from the end of the previous byte -- the
 *     master (SPI mode 0) samples at the next rising edge, long after;
 *   - CS high gates everything: no clocks reach the card and MISO idles high,
 *     but the state survives, as a real card's does between the driver's
 *     calls of an open CMD18 stream.
 * The one-byte look-ahead (txb is prepared a byte early) is invisible to the
 * driver: whatever was prepared when CS dropped is simply the next byte
 * clocked when it comes back.
 *
 * Counters (read by the testbench through the hierarchy): n12/n17/n18 count
 * the commands, violations counts protocol misuse -- a command while a read
 * is open other than CMD12, or one sent into the busy bytes of a response.
 * The data pattern is the same as the host test's, img().
 */

module sdcard_model (
    input  wire sck,
    input  wire mosi,
    input  wire cs_n,
    output wire miso
);

    localparam [31:0] NSECT = 32'h0010_0000;  /* 1 Mi sectors x 512 B = 512 MiB card; also the illegal-address threshold: LBA >= NSECT reads NAK (8'h05) */

    function [7:0] img;
        input [31:0] n;
        input [31:0] i;
        reg   [31:0] t;
        begin
            t   = n * 37 + i * 11 + (n >> 8) * 5 + (i >> 8) + 1;
            img = t[7:0];
        end
    endfunction

    reg [2:0] bitn = 3'd0;
    reg [7:0] rxsr = 8'h00;
    reg [7:0] txb  = 8'hFF;

    assign miso = cs_n ? 1'b1 : txb[3'd7 - bitn];

    reg        inited = 1'b0, app = 1'b0, was_app;
    integer    acmd41_polls = 0;
    integer    fidx = 0;
    reg [7:0]  fr [0:5];
    /* The card's queued response bytes: R1s pushed by card_exec, consumed
     * one per MISO byte before any open-read data (rq_head..rq_tail, 16
     * deep -- more queued responses than a card ever emits back-to-back;
     * card_byte's violation scan walks exactly this window). */
    reg [7:0]  respq [0:15];
    integer    rq_head = 0, rq_tail = 0;
    reg        rd_active = 1'b0, rd_multi = 1'b0;
    reg [31:0] rd_lba = 32'd0;
    integer    rd_gap = 0, rd_pos = 0;
    integer    n12 = 0, n17 = 0, n18 = 0, violations = 0;

    reg [7:0]  gen;
    reg [31:0] arg;
    integer    cmd, q;

    task rq_push;
        input [7:0] b;
        begin
            respq[rq_tail % 16] = b;
            rq_tail = rq_tail + 1;
        end
    endtask

    /* one more byte of the open read, as the C mock's read_gen() */
    task read_gen;
        begin
            if (rd_gap > 0) begin
                rd_gap = rd_gap - 1;
                gen = 8'hFF;
            end else begin
                if (rd_pos == 0)        gen = 8'hFE;
                else if (rd_pos <= 512) gen = img(rd_lba, rd_pos - 1);
                else                    gen = (rd_pos == 513) ? 8'hAA : 8'h55;
                rd_pos = rd_pos + 1;
                if (rd_pos == 515) begin
                    rd_pos = 0;
                    rd_gap = 1;
                    rd_lba = rd_lba + 1;
                    if (!rd_multi) rd_active = 1'b0;
                end
            end
        end
    endtask

    task card_exec;
        begin
            cmd = fr[0] & 8'h3F;
            arg = {fr[1], fr[2], fr[3], fr[4]};
            was_app = app;
            app = 1'b0;

            rq_push(8'hFF);                 /* one byte of response latency */
            case (cmd)
                0:  begin inited = 1'b0; acmd41_polls = 0; rq_push(8'h01); end
                8:  begin rq_push(8'h01); rq_push(8'h00); rq_push(8'h00);
                          rq_push(8'h01); rq_push(8'hAA); end
                55: begin app = 1'b1; rq_push(inited ? 8'h00 : 8'h01); end
                41: begin
                        if (!was_app) rq_push(8'h05);
                        else begin
                            acmd41_polls = acmd41_polls + 1;
                            /* answer busy (8'h01) for the first two polls,
                             * ready on the third: enough to make the driver
                             * see a real (short) poll loop, not a card that
                             * is instantly ready */
                            if (acmd41_polls >= 3) begin inited = 1'b1; rq_push(8'h00); end
                            else                   rq_push(8'h01);
                        end
                    end
                58: begin rq_push(inited ? 8'h00 : 8'h05);
                          rq_push(8'hC0); rq_push(8'hFF); rq_push(8'h80); rq_push(8'h00); end
                16: rq_push(8'h00);
                12: begin
                        n12 = n12 + 1;
                        if (!rd_active) violations = violations + 1;
                        rd_active = 1'b0;
                        /* stuff byte (the 0xFF above), R1, then busy */
                        rq_push(8'h00); rq_push(8'h00); rq_push(8'h00); rq_push(8'h00);
                    end
                17, 18: begin
                        if (!inited || arg >= NSECT) rq_push(8'h05);
                        else begin
                            if (cmd == 17) n17 = n17 + 1; else n18 = n18 + 1;
                            rd_active = 1'b1;
                            rd_multi  = (cmd == 18);
                            rd_lba    = arg;
                            rd_gap    = 1;
                            rd_pos    = 0;
                            rq_push(8'h00);
                        end
                    end
                default: rq_push(8'h05);
            endcase
        end
    endtask

    /* a whole byte arrived: consume it, then prepare the next one to send */
    task card_byte;
        input [7:0] rx;
        begin
            if (fidx > 0) begin
                fr[fidx] = rx;
                fidx = fidx + 1;
                if (fidx == 6) begin fidx = 0; card_exec; end
            end else if (rx[7:6] == 2'b01) begin
                if (rd_active && rx[5:0] != 6'd12) violations = violations + 1;
                /* starting a command while a queued 8'h00 (a ready R1) is
                 * still unconsumed means the host ignored a busy card */
                for (q = rq_head; q < rq_tail; q = q + 1)
                    if (respq[q % 16] == 8'h00) violations = violations + 1;
                rq_head = 0; rq_tail = 0;
                fr[0] = rx;
                fidx  = 1;
            end

            if (fidx > 0)                  txb = 8'hFF;
            else if (rq_tail > rq_head)    begin txb = respq[rq_head % 16]; rq_head = rq_head + 1; end
            else if (rd_active)            begin read_gen; txb = gen; end
            else                           txb = 8'hFF;
        end
    endtask

    always @(posedge sck or posedge cs_n) begin
        if (cs_n) begin
            bitn = 3'd0;
        end else begin
            rxsr = {rxsr[6:0], mosi};
            if (bitn == 3'd7) begin
                bitn = 3'd0;
                card_byte(rxsr);
            end else begin
                bitn = bitn + 3'd1;
            end
        end
    end

endmodule
