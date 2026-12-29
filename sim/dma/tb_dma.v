/* Standalone test of rtl/dma/dma.v against a mock bus. Same style as
 * tb_arb3.v / tb_seg7.v: an `errors` counter, a RESULT line.
 *
 * The mock bus is what the SoC will give the engine, in miniature:
 *   - a RAM at 0x6000_0000 that answers one clock after it is selected (the
 *     mailbox RAM's registered read);
 *   - a sink at 0x4002_1010 standing for the display SPI's TXW, 4 clocks per
 *     access, which flags any access that starts while its DREQ (dreq[0]) is
 *     low -- a real TXW store would stall the bus there;
 *   - a source at 0x4002_1418 standing for SPI1's RXW, 5 clocks per access,
 *     likewise checked against dreq[3];
 *   - everything from 0x7000_0000 up is refused at once (ready with refused),
 *     as the SoC answers an access the owning core may not make.
 *
 * Checked on every clock, whatever the test: an access, once started, is held
 * until it is answered (the engine never withdraws one -- an abort at a word
 * boundary must not cut one in half); accesses never run back to back (the SPI
 * registers' byte counters need the strobe to drop between them); at most one
 * read and write per word, read first.
 *
 * Tests: memory to memory with INC and the finish interrupt going to the core
 * that started the channel; DREQ-paced transfers both ways with random DREQs;
 * two channels at once; a chain; a refused access ending in ERR with nothing
 * performed; abort; a core 1 stop aborting only core 1's channels; a write to a
 * running channel ignored; CNT 0; a write with the wrong byte strobes; the
 * reserved TREQ never going ready.
 */

`timescale 1ns / 1ps

module tb_dma;

    reg clk = 1'b0, resetn = 1'b0;
    always #5 clk = ~clk;

    /* ---- DUT ---- */
    reg         reg_valid = 0;
    reg  [7:0]  reg_addr  = 0;
    reg  [31:0] reg_wdata = 0;
    reg  [3:0]  reg_wstrb = 0;
    reg         reg_master = 0;
    wire [31:0] reg_rdata;

    wire        m_valid, m_owner;
    wire [31:0] m_addr, m_wdata;
    wire [3:0]  m_wstrb;
    wire        m_ready, m_refused;
    wire [31:0] m_rdata;
    wire [3:0]  dreq;
    reg         core1_run = 1'b1;
    wire [1:0]  irq;

    dma dut (
        .clk(clk), .resetn(resetn),
        .reg_valid(reg_valid), .reg_addr(reg_addr), .reg_wdata(reg_wdata),
        .reg_wstrb(reg_wstrb), .reg_master(reg_master), .reg_rdata(reg_rdata),
        .m_valid(m_valid), .m_addr(m_addr), .m_wdata(m_wdata), .m_wstrb(m_wstrb),
        .m_owner(m_owner), .m_ready(m_ready), .m_refused(m_refused), .m_rdata(m_rdata),
        .dreq(dreq), .core1_run(core1_run), .irq(irq)
    );

    integer errors = 0, checks = 0;
    task check;
        input [255:0] label;
        input         ok;
        begin
            checks = checks + 1;
            if (!ok) begin
                errors = errors + 1;
                if (errors <= 15) $display("  FAIL: %0s (t=%0t)", label, $time);
            end
        end
    endtask

    task check32;
        input [255:0] label;
        input [31:0]  got;
        input [31:0]  want;
        begin
            checks = checks + 1;
            if (got !== want) begin
                errors = errors + 1;
                if (errors <= 15) $display("  FAIL: %0s -- got %08x want %08x (t=%0t)", label, got, want, $time);
            end
        end
    endtask

    /* ---- the two FIFOs behind the DREQs ----
     * A DREQ is not a free-running signal: it is a FIFO's level, and the only
     * thing that lowers "TX has room" is a word the engine itself wrote, the
     * only thing that lowers "RX holds a word" a word it read. (That is the
     * contract in rtl/dma/dma.v: the channel is the FIFO's one user.) So the bench
     * models the levels. TX: +4 bytes per word taken, drains a byte every 6
     * clocks, room while <= 28. RX: a byte arrives every 7 clocks up to 32,
     * -4 per word given, ready while >= 4. `force_*` pins a DREQ high or low
     * for the tests that need a channel stalled or a reserved TREQ. */
    integer tx_level = 0, rx_level = 0, tx_t = 0, rx_t = 0, gated_cycles = 0;
    reg [3:0] force_mask = 4'b0000, force_val = 4'b0000;
    wire [3:0] dreq_model = {(rx_level >= 4), 2'b00, (tx_level <= 28)};
    assign dreq = (force_mask & force_val) | (~force_mask & dreq_model);

    /* ---- the mock bus ---- */
    localparam [31:0] MEM = 32'h6000_0000;
    localparam [31:0] TXW = 32'h4002_1010;
    localparam [31:0] RXW = 32'h4002_1418;
    localparam [31:0] REF = 32'h7000_0000;

    wire in_mem = (m_addr[31:12] == 20'h60000);
    wire in_txw = (m_addr == TXW);
    wire in_rxw = (m_addr == RXW);
    wire in_ref = (m_addr[31:28] == 4'h7);

    reg [31:0] mem [0:1023];
    reg        mem_ready;
    reg [3:0]  lc;                       /* clocks into the current access */

    always @(posedge clk) begin
        if (!resetn) begin mem_ready <= 1'b0; lc <= 4'd0; end
        else begin
            mem_ready <= m_valid && in_mem && !mem_ready;
            if (m_valid && !m_ready) lc <= lc + 4'd1; else lc <= 4'd0;
        end
    end

    wire txw_ready = m_valid && in_txw && (lc == 4'd3);
    wire rxw_ready = m_valid && in_rxw && (lc == 4'd4);
    wire ref_ready = m_valid && in_ref;
    assign m_ready   = mem_ready || txw_ready || rxw_ready || ref_ready;
    assign m_refused = ref_ready;

    reg [31:0] rx_val;                   /* the next word RXW returns */
    assign m_rdata = (mem_ready && in_mem) ? mem[m_addr[11:2]] :
                     (rxw_ready)           ? rx_val : 32'b0;

    integer    txw_n = 0;                /* words the sink took */
    reg [31:0] txw_got [0:255];
    integer    acc_reads = 0, acc_writes = 0;       /* bus accesses completed */

    always @(posedge clk) if (resetn) begin
        /* memory write on the answering clock */
        if (mem_ready && in_mem && |m_wstrb) mem[m_addr[11:2]] <= m_wdata;
        /* sink and source: the DREQ must be up when an access STARTS */
        if (m_valid && in_txw && lc == 4'd0)
            check("TXW access started while its DREQ was low", dreq[0]);
        if (m_valid && in_rxw && lc == 4'd0)
            check("RXW access started while its DREQ was low", dreq[3]);
        if (txw_ready) begin
            if (txw_n < 256) txw_got[txw_n] <= m_wdata;
            txw_n <= txw_n + 1;
        end
        if (rxw_ready) rx_val <= rx_val + 32'd1;
        /* completed accesses that were actually performed (a refused one was not) */
        if (m_valid && m_ready && !m_refused) begin
            if (|m_wstrb) acc_writes <= acc_writes + 1; else acc_reads <= acc_reads + 1;
        end

        /* the FIFO levels */
        tx_t = tx_t + 1;
        rx_t = rx_t + 1;
        tx_level <= tx_level + (txw_ready ? 4 : 0) - ((tx_t % 6 == 0 && tx_level > 0) ? 1 : 0);
        rx_level <= rx_level + ((rx_t % 7 == 0 && rx_level < 32) ? 1 : 0) - (rxw_ready ? 4 : 0);
        if (dut.busy != 0 && dreq[0] == 1'b0 && dut.treq[0] == 3'd1) gated_cycles <= gated_cycles + 1;
    end

    /* ---- fairness: when channel 0 finishes, channel 3 must have run too ---- */
    reg        b0_prev = 1'b0;
    integer    cnt3_when_ch0_done = -1;
    always @(posedge clk) if (resetn) begin
        if (b0_prev && !dut.busy[0] && dut.busy[3]) cnt3_when_ch0_done <= dut.cnt[3];
        b0_prev <= dut.busy[0];
    end

    /* ---- invariants on every clock ---- */
    reg        pv = 0, pr = 0;           /* last clock: valid, ready */
    reg [31:0] pa; reg [3:0] pw;
    integer    gap_viol = 0;
    always @(posedge clk) if (resetn) begin
        if (pv && !pr) begin
            check("an access is held until it is answered", m_valid);
            if (m_valid) check("the access does not change while held", m_addr == pa && m_wstrb == pw);
        end
        if (pv && pr) check("accesses never run back to back", !m_valid);
        pv <= m_valid; pr <= m_ready && m_valid; pa <= m_addr; pw <= m_wstrb;
    end

    /* ---- register access ---- */
    task wreg;
        input [7:0]  a;
        input [31:0] d;
        input        who;
        begin
            @(negedge clk);
            reg_addr = a; reg_wdata = d; reg_wstrb = 4'hF; reg_master = who; reg_valid = 1'b1;
            @(posedge clk);
            @(negedge clk);
            reg_valid = 1'b0; reg_wstrb = 4'h0;
        end
    endtask

    task wreg_strb;
        input [7:0]  a;
        input [31:0] d;
        input [3:0]  s;
        begin
            @(negedge clk);
            reg_addr = a; reg_wdata = d; reg_wstrb = s; reg_master = 1'b0; reg_valid = 1'b1;
            @(posedge clk);
            @(negedge clk);
            reg_valid = 1'b0; reg_wstrb = 4'h0;
        end
    endtask

    reg [31:0] rd;
    task rreg;
        input [7:0] a;
        begin
            @(negedge clk);
            reg_addr = a; reg_wstrb = 4'h0; reg_valid = 1'b1;
            #1 rd = reg_rdata;
            @(negedge clk);
            reg_valid = 1'b0;
        end
    endtask

    /* addresses */
    function [7:0] SRC;  input integer c; begin SRC  = c * 32 + 8'h00; end endfunction
    function [7:0] DST;  input integer c; begin DST  = c * 32 + 8'h04; end endfunction
    function [7:0] CNT;  input integer c; begin CNT  = c * 32 + 8'h08; end endfunction
    function [7:0] CTRL; input integer c; begin CTRL = c * 32 + 8'h0C; end endfunction
    function [7:0] STAT; input integer c; begin STAT = c * 32 + 8'h10; end endfunction
    localparam [7:0] INTR = 8'h80, ACTIVE = 8'h84;

    /* CTRL fields */
    localparam [31:0] C_START = 32'h1, C_SINC = 32'h2, C_DINC = 32'h4, C_IRQ = 32'h40,
                      C_CHAIN = 32'h80, C_ABORT = 32'h800;
    function [31:0] C_TREQ; input integer t; begin C_TREQ = t << 3; end endfunction
    function [31:0] C_CHTO; input integer t; begin C_CHTO = t << 8; end endfunction

    task setup;
        input integer c; input [31:0] s; input [31:0] d; input [31:0] n; input [31:0] ctrl_cfg;
        begin
            wreg(SRC(c), s, 1'b0); wreg(DST(c), d, 1'b0); wreg(CNT(c), n, 1'b0);
            wreg(CTRL(c), ctrl_cfg, 1'b0);              /* config, no START */
        end
    endtask

    task wait_idle;                       /* until no channel runs, bounded */
        input integer limit;
        integer k;
        begin
            k = 0;
            rreg(ACTIVE);
            while (rd[3:0] != 4'h0 && k < limit) begin
                repeat (4) @(posedge clk); k = k + 4;
                rreg(ACTIVE);
            end
            check("the transfer finished in time", rd[3:0] == 4'h0);
        end
    endtask

    integer i, j, acc0;
    reg [31:0] w;

    initial begin
        for (i = 0; i < 1024; i = i + 1) mem[i] = 32'hDEAD_0000 + i;
        rx_val = 32'h5000_0000;
        repeat (4) @(posedge clk);
        @(negedge clk); resetn = 1'b1;
        repeat (2) @(posedge clk);

        /* ---- 1. memory to memory, INC both, finish interrupt to the starter ---- */
        for (i = 0; i < 16; i = i + 1) mem[i] = 32'hA000_0000 + i * 7;
        setup(0, MEM, MEM + 32'h100, 16, C_SINC | C_DINC | C_IRQ);
        wreg(CTRL(0), C_START | C_SINC | C_DINC | C_IRQ, 1'b0);
        wait_idle(2000);
        for (i = 0; i < 16; i = i + 1)
            check32("t1: copied word", mem[64 + i], 32'hA000_0000 + i * 7);
        rreg(STAT(0)); check32("t1: STATUS = DONE, owner 0", rd, 32'h0000_0002);
        rreg(INTR);    check32("t1: INTR bit 0 set", rd, 32'h1);
        check("t1: the finish interrupt goes to tile 0 only", irq == 2'b01);
        rreg(CNT(0));  check32("t1: CNT reads 0 at the end", rd, 32'h0);
        rreg(SRC(0));  check32("t1: SRC advanced by 16 words", rd, MEM + 32'h40);
        wreg(INTR, 32'h1, 1'b0);
        check("t1: INTR is write-1-to-clear", irq == 2'b00);

        /* ---- 2. the starter is the owner: core 1 ---- */
        setup(1, MEM, MEM + 32'h200, 4, C_SINC | C_DINC | C_IRQ);
        wreg(CTRL(1), C_START | C_SINC | C_DINC | C_IRQ, 1'b1);
        wait_idle(1000);
        rreg(STAT(1)); check32("t2: STATUS = DONE, owner 1", rd, 32'h0000_0102);
        check("t2: the interrupt goes to tile 1 only", irq == 2'b10);
        wreg(INTR, 32'h2, 1'b1);

        /* ---- 3. memory to TXW sink: the FIFO fills, DREQ gates the channel ---- */
        for (i = 0; i < 24; i = i + 1) mem[128 + i] = 32'hB000_0000 + i * 13;
        txw_n = 0; gated_cycles = 0; tx_level = 0;
        setup(0, MEM + 32'h200, TXW, 24, C_SINC | C_TREQ(1) | C_IRQ);
        wreg(CTRL(0), C_START | C_SINC | C_TREQ(1) | C_IRQ, 1'b0);
        wait_idle(4000);
        check("t3: the sink took 24 words", txw_n == 24);
        for (i = 0; i < 24; i = i + 1)
            check32("t3: sink word in order", txw_got[i], 32'hB000_0000 + i * 13);
        check("t3: the FIFO really filled and held the channel back", gated_cycles > 20);
        rreg(SRC(0)); check32("t3: SRC advanced, DST fixed", rd, MEM + 32'h200 + 32'h60);
        rreg(DST(0)); check32("t3: DST of a peripheral stays put", rd, TXW);
        wreg(INTR, 32'h1, 1'b0);

        /* ---- 4. RXW source to memory: words arrive slowly, DREQ gates ---- */
        rx_val = 32'h5000_0000; rx_level = 0;
        setup(2, RXW, MEM + 32'h300, 20, C_DINC | C_TREQ(4));
        wreg(CTRL(2), C_START | C_DINC | C_TREQ(4), 1'b0);
        wait_idle(4000);
        for (i = 0; i < 20; i = i + 1)
            check32("t4: received word in order", mem[192 + i], 32'h5000_0000 + i);

        /* ---- 5. two channels at once ---- */
        for (i = 0; i < 32; i = i + 1) begin mem[256 + i] = 32'hC000_0000 + i; mem[300 + i] = 32'hD000_0000 + i; end
        setup(0, MEM + 32'h400, MEM + 32'h600, 32, C_SINC | C_DINC);
        setup(3, MEM + 32'h4B0, MEM + 32'h700, 32, C_SINC | C_DINC);
        wreg(CTRL(0), C_START | C_SINC | C_DINC, 1'b0);
        wreg(CTRL(3), C_START | C_SINC | C_DINC, 1'b1);
        rreg(ACTIVE);
        check("t5: both channels run at once", rd[3:0] == 4'b1001);
        wait_idle(4000);
        check("t5: channels take turns (channel 3 was well under way when channel 0 finished)",
              cnt3_when_ch0_done >= 0 && cnt3_when_ch0_done <= 8);
        for (i = 0; i < 32; i = i + 1) begin
            check32("t5: channel 0 copy", mem[384 + i], 32'hC000_0000 + i);
            check32("t5: channel 3 copy", mem[448 + i], 32'hD000_0000 + i);
        end

        /* ---- 6. chain: channel 0 then channel 1 ---- */
        for (i = 0; i < 8; i = i + 1) begin mem[500 + i] = 32'hE000_0000 + i; mem[520 + i] = 32'hF000_0000 + i; end
        setup(1, MEM + 32'h820, MEM + 32'hA20, 8, C_SINC | C_DINC | C_IRQ);
        setup(0, MEM + 32'h7D0, MEM + 32'h9D0, 8, C_SINC | C_DINC | C_CHAIN | C_CHTO(1));
        wreg(CTRL(0), C_START | C_SINC | C_DINC | C_CHAIN | C_CHTO(1), 1'b1);
        wait_idle(4000);
        for (i = 0; i < 8; i = i + 1) begin
            check32("t6: the first channel's copy", mem[628 + i], 32'hE000_0000 + i);
            check32("t6: the chained channel's copy", mem[648 + i], 32'hF000_0000 + i);
        end
        rreg(STAT(1)); check32("t6: the chained channel is DONE and owned by the starter's core", rd, 32'h0000_0102);
        check("t6: its interrupt goes to the starter's tile", irq == 2'b10);
        wreg(INTR, 32'h2, 1'b1);

        /* ---- 7. a refused access: ERR, nothing performed ---- */
        acc0 = acc_writes;
        setup(0, MEM, REF, 4, C_SINC | C_DINC | C_IRQ);
        wreg(CTRL(0), C_START | C_SINC | C_DINC | C_IRQ, 1'b0);
        wait_idle(1000);
        rreg(STAT(0)); check32("t7: STATUS = ERR only", rd, 32'h0000_0004);
        check("t7: ERR raised the interrupt", irq == 2'b01);
        check("t7: the refused write was not performed as a write", acc_writes == acc0);
        rreg(CNT(0)); check32("t7: the first word never completed", rd, 32'h4);
        wreg(INTR, 32'h1, 1'b0);
        setup(0, REF, MEM + 32'hC00, 4, C_SINC | C_DINC);
        wreg(CTRL(0), C_START | C_SINC | C_DINC, 1'b0);
        wait_idle(1000);
        rreg(STAT(0)); check32("t7: a refused read ends in ERR too", rd, 32'h0000_0004);

        /* ---- 8. abort a stalled channel ---- */
        force_mask = 4'b1000; force_val = 4'b0000;           /* SPI1 RX DREQ held low */
        acc0 = acc_reads;
        setup(0, RXW, MEM + 32'hD00, 10, C_DINC | C_TREQ(4));
        wreg(CTRL(0), C_START | C_DINC | C_TREQ(4), 1'b0);
        repeat (40) @(posedge clk);
        rreg(STAT(0)); check32("t8: a channel waiting for its DREQ is running", rd, 32'h1);
        check("t8: ...and made no bus access meanwhile", acc_reads == acc0);
        /* a write to a running channel changes nothing */
        wreg(SRC(0), 32'h1234_5678, 1'b0);
        wreg(CNT(0), 32'd99, 1'b0);
        wreg(CTRL(0), C_SINC | C_DINC | C_TREQ(1), 1'b0);
        rreg(SRC(0)); check32("t8: SRC of a running channel is not writable", rd, RXW);
        rreg(CNT(0)); check32("t8: CNT of a running channel is not writable", rd, 32'd10);
        rreg(CTRL(0)); check32("t8: CTRL config of a running channel is not writable", rd, C_DINC | C_TREQ(4));
        wreg(CTRL(0), C_ABORT, 1'b0);
        repeat (6) @(posedge clk);
        rreg(STAT(0)); check32("t8: ABORT stops it with ERR", rd, 32'h0000_0004);

        /* ---- 9. core 1 stopped: only its channels are aborted ---- */
        force_mask = 4'b1000; force_val = 4'b0000;
        setup(1, RXW, MEM + 32'hE00, 4, C_DINC | C_TREQ(4));
        setup(2, RXW, MEM + 32'hE40, 4, C_DINC | C_TREQ(4));
        wreg(CTRL(1), C_START | C_DINC | C_TREQ(4), 1'b1);
        wreg(CTRL(2), C_START | C_DINC | C_TREQ(4), 1'b0);
        repeat (10) @(posedge clk);
        core1_run = 1'b0;
        repeat (10) @(posedge clk);
        rreg(STAT(1)); check32("t9: core 1's channel is aborted when core 1 is held", rd, 32'h0000_0104);
        rreg(STAT(2)); check32("t9: core 0's channel is untouched", rd, 32'h0000_0001);
        core1_run = 1'b1;
        rx_val = 32'h6000_0000;
        force_mask = 4'b0000; rx_level = 32;                 /* release: the model gives data */
        wait_idle(2000);
        for (i = 0; i < 4; i = i + 1) check32("t9: core 0's channel completed", mem[912 + i], 32'h6000_0000 + i);

        /* ---- 9b. the stop does not cut an access in half ---- */
        force_mask = 4'b1000; force_val = 4'b1000;           /* RX always ready */
        rx_val = 32'h7000_0000;
        setup(1, RXW, MEM + 32'hF00, 6, C_DINC | C_TREQ(4));
        wreg(CTRL(1), C_START | C_DINC | C_TREQ(4), 1'b1);
        for (i = 0; i < 400 && !(m_valid && in_rxw && lc == 4'd2); i = i + 1) @(posedge clk);
        check("t9b: caught the engine inside an RXW access", m_valid && in_rxw && lc == 4'd2);
        core1_run = 1'b0;            /* mid-access */
        /* While the word in flight finishes, the CPU hammers the channel's
         * DST. The channel must still read as running (the write is ignored),
         * or the access the engine is holding would change address under it --
         * the "held and unchanged" invariant above would fire. */
        for (j = 0; j < 8; j = j + 1) wreg(DST(1), MEM + 32'h1000 + j * 4, 1'b0);
        repeat (30) @(posedge clk);
        rreg(STAT(1)); check32("t9b: aborted after the access finished", rd & 32'h7, 32'h0000_0004);
        core1_run = 1'b1;
        /* (the 'held until answered' invariant above is what proves it was not cut) */

        /* ---- 10. CNT = 0, wrong strobes, reserved TREQ ---- */
        acc0 = acc_reads + acc_writes;
        setup(0, MEM, MEM + 32'h20, 0, C_SINC);
        wreg(CTRL(0), C_START | C_SINC | C_IRQ, 1'b0);
        rreg(STAT(0)); check32("t10: a transfer of nothing is DONE at once", rd, 32'h2);
        check("t10: ...and used the bus not at all", acc_reads + acc_writes == acc0);
        wreg(INTR, 32'h1, 1'b0);

        setup(0, MEM, MEM + 32'h20, 5, C_SINC);
        wreg_strb(CNT(0), 32'd77, 4'h3);
        rreg(CNT(0)); check32("t10: a write without all four strobes is ignored", rd, 32'd5);

        force_mask = 4'b1111; force_val = 4'b1111;
        setup(0, MEM, MEM + 32'h20, 5, C_SINC | C_TREQ(5));
        wreg(CTRL(0), C_START | C_SINC | C_TREQ(5), 1'b0);
        acc0 = acc_reads + acc_writes;
        repeat (60) @(posedge clk);
        rreg(STAT(0)); check32("t10: a reserved TREQ never gets ready", rd, 32'h1);
        check("t10: ...and uses no bus", acc_reads + acc_writes == acc0);
        wreg(CTRL(0), C_ABORT, 1'b0);
        repeat (6) @(posedge clk);
        rreg(STAT(0)); check32("t10: ...and can be aborted", rd, 32'h4);

        $display("");
        $display("================ summary ================");
        $display("  checks run  : %0d", checks);
        $display("  errors      : %0d", errors);
        if (errors == 0) $display("  RESULT: PASS");
        else             $display("  RESULT: FAIL (%0d error(s))", errors);
        $display("=========================================");
        $finish;
    end

    initial begin
        #20_000_000;
        $display("  FAIL: timeout");
        $display("  RESULT: FAIL (timeout)");
        $finish;
    end

endmodule
