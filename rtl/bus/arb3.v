/* 3:1 round-robin arbiter for the shared slaves the DMA can reach (the two SPI
 * blocks and the mailbox RAM, see rtl/soc/soc.v): rtl/bus/arb2.v's protocol with a
 * third master, the DMA engine (rtl/dma/dma.v), beside tile 0 and tile 1. Read
 * rtl/bus/arb2.v first; everything it says about a transaction, the grant being
 * held until the handshake, and the ready going only to the granted master
 * holds here unchanged. What a third master changes is only the choice of who
 * is next, and one extra output.
 *
 * Round robin. `owner` is the master granted last. When the slave is free (not
 * locked) the masters are tried in the order owner+1, owner+2, owner: the first
 * one that asks wins, so a master gets the slave again only when neither of the
 * others is asking. With all three asking they take it in turn, and a waiting
 * master waits for at most the two transactions ahead of it, however long the
 * slave stalls on each -- none can starve another. With nobody asking the grant
 * stays on the owner (the idle default arb2 has too), so a lone request reaches
 * the slave in the cycle it is raised.
 *
 * The DMA is the lowest-stakes of the three masters (it moves a word every few
 * tens of clocks at most, and waits on a peripheral's DREQ besides), but it is
 * not given a lower priority: a fixed priority would let a core that streams
 * to the same slave starve it, or the reverse, and the plain rotation costs
 * nothing extra.
 *
 * s_master keeps arb2's meaning -- "this transaction is tile 1's" -- and is 0
 * for tile 0 AND for the DMA: the SoC uses it only to tell core 1's accesses
 * apart (the stop handshake counts transactions an arbiter is serving core 1,
 * rtl/soc/soc.v's t1_busy), and a DMA transaction is not one. s_dma says it is the
 * DMA's. m1_held likewise stays "core 1's transaction is in progress".
 */

module arb3 #(
    parameter integer AW = 32
) (
    input               clk,
    input               resetn,

    /* master 0 (tile 0) */
    input               m0_valid,
    output              m0_ready,
    input      [AW-1:0] m0_addr,
    input      [31:0]   m0_wdata,
    input      [ 3:0]   m0_wstrb,

    /* master 1 (tile 1) */
    input               m1_valid,
    output              m1_ready,
    output              m1_held,   /* master 1's transaction is granted and still waiting for the slave */
    input      [AW-1:0] m1_addr,
    input      [31:0]   m1_wdata,
    input      [ 3:0]   m1_wstrb,

    /* master 2 (the DMA engine) */
    input               m2_valid,
    output              m2_ready,
    output              m2_held,   /* master 2's transaction is granted and still waiting for the slave */
    input      [AW-1:0] m2_addr,
    input      [31:0]   m2_wdata,
    input      [ 3:0]   m2_wstrb,

    /* toward the slave */
    output              s_valid,
    input               s_ready,
    output     [AW-1:0] s_addr,
    output     [31:0]   s_wdata,
    output     [ 3:0]   s_wstrb,
    output              s_master,  /* 1 = tile 1's transaction (0 for tile 0 and for the DMA) */
    output              s_dma      /* 1 = the DMA's transaction */
);

    reg [1:0] owner;    /* master granted last: 0, 1 or 2 */
    reg       locked;   /* that master's transaction is still waiting for the slave's ready */

    wire [2:0] req = {m2_valid, m1_valid, m0_valid};

    /* The master after `owner` in the rotation, and the one after that. */
    wire [1:0] n1 = (owner == 2'd2) ? 2'd0 : owner + 2'd1;
    wire [1:0] n2 = (n1    == 2'd2) ? 2'd0 : n1    + 2'd1;

    /* Keep the grant while a transaction is in progress; otherwise the first
     * asking master in the order owner+1, owner+2, owner. */
    wire [1:0] pick  = req[n1] ? n1 : req[n2] ? n2 : owner;
    wire [1:0] grant = locked ? owner : pick;

    always @(posedge clk) begin
        if (!resetn) begin
            owner  <= 2'd0;
            locked <= 1'b0;
        end else begin
            owner  <= grant;
            locked <= s_valid && !s_ready;
        end
    end

    assign s_valid  = req[grant];
    assign s_addr   = (grant == 2'd1) ? m1_addr  : (grant == 2'd2) ? m2_addr  : m0_addr;
    assign s_wdata  = (grant == 2'd1) ? m1_wdata : (grant == 2'd2) ? m2_wdata : m0_wdata;
    assign s_wstrb  = (grant == 2'd1) ? m1_wstrb : (grant == 2'd2) ? m2_wstrb : m0_wstrb;
    assign s_master = (grant == 2'd1);
    assign s_dma    = (grant == 2'd2);

    assign m1_held  = locked && (owner == 2'd1);
    assign m2_held  = locked && (owner == 2'd2);

    assign m0_ready = s_ready && m0_valid && (grant == 2'd0);
    assign m1_ready = s_ready && m1_valid && (grant == 2'd1);
    assign m2_ready = s_ready && m2_valid && (grant == 2'd2);

endmodule
