/* Generic 2:1 round-robin arbiter for one shared slave of the uncore
 * (rtl/soc/soc.v): two picorv32-style valid/ready masters -- tile 0's and tile
 * 1's ext_* ports, already decoded down to "this master wants THIS slave" --
 * in front of one valid/ready slave. rtl/soc/soc.v puts one in front of every
 * shared slave (each peripheral block, SPICFG, the IPC block, the mailbox
 * RAM, the DMA engine's registers), so two cores reaching different slaves
 * proceed in parallel and only two cores reaching the same one take turns.
 * A master that is waiting simply sees its ready low, exactly as if the
 * slave itself were stalling. (The boot ROM is deliberately not in this
 * list: it is dual-ported, one read port per tile, so it needs no arbiter
 * -- see rtl/soc/bootrom.v. The DMA engine additionally masters the two SPI
 * blocks and the mailbox RAM, through rtl/bus/arb3.v, this module plus a third
 * master.)
 *
 * What one "transaction" is, and why the grant is held across it: a slave
 * may hold ready low for many cycles -- a UART, SPI or I2C data write blocks
 * until the byte is out, the mailbox RAM answers a read one cycle late --
 * and the slave's own state machine is in the middle of THAT master's access
 * the whole time (spi_master.v has latched its byte, bram.v is fetching its
 * word). Moving the grant in the middle would hand the other master a ready,
 * or read data, that belong to someone else. So once a master is granted
 * and the slave has not answered yet, `locked` keeps the grant on it until
 * its handshake completes (valid && ready) -- not until its valid drops,
 * which is what rtl/bus/arb_flash.v uses for a cache's whole held line fill.
 * Here every transaction is one handshake; ending the hold at the handshake
 * means the arbiter needs no assumption about how soon a master can raise
 * valid again (picorv32 happens to always leave one idle cycle, but nothing
 * here relies on it), and a master that asks again at once re-arbitrates
 * like any new request, so it cannot keep the slave for a run of accesses
 * while the other one waits.
 *
 * The hold also ends if the granted master gives up without a handshake.
 * `locked` is recomputed every cycle from the granted master's live valid,
 * so a dropped valid releases the slave on the next cycle. What the slave
 * makes of an abandoned access is its own business, and for a stalling
 * peripheral it is not harmless (the byte still goes out, and a later access
 * can be answered by it), so nothing in the SoC abandons one on purpose:
 * rtl/soc/soc.v stops core 1 only when no arbiter is serving it an unfinished
 * transaction, and uses m1_held to let the one already in progress finish --
 * see "Core 1's run control" there.
 *
 * Round robin: `owner` is the master granted last. When the slave is free
 * (not locked), the master that is NOT the owner wins if it asks; the owner
 * gets it again only when the other one is not asking. So whenever both
 * want the slave they alternate access by access, and a waiting master
 * waits for at most the one transaction already in progress -- neither can
 * starve the other, however long the other's accesses stall.
 *
 * The grant is decided combinationally, like rtl/bus/arb_flash.v's: a lone
 * request reaches the slave in the cycle it is raised, so a core with the
 * uncore to itself (today: core 0 while core 1 is held) sees exactly the
 * cycle counts it had with no arbiter, and handing over after a transaction
 * costs no idle cycle either -- the cycle after the owner's handshake,
 * `locked` is already clear and a waiting master is granted.
 *
 * The slave's ready goes back only to the granted master, and only while
 * that master is asking; the read data is broadcast (rtl/soc/soc.v hands every
 * slave's rdata to both tiles' reply muxes), since a master that does not
 * see ready never samples it. s_master tells the slave which master it is
 * serving (valid with s_valid): the IPC block answers CORE_ID with it and
 * checks the core0-only registers against it.
 *
 * AW is the number of address bits forwarded: the shared slaves decode only
 * an offset inside their own window (the window itself was matched per
 * master before the arbiter), so muxing all 32 bits would be wasted logic.
 */

module arb2 #(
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

    /* toward the slave */
    output              s_valid,
    input               s_ready,
    output     [AW-1:0] s_addr,
    output     [31:0]   s_wdata,
    output     [ 3:0]   s_wstrb,
    output              s_master   /* 0 or 1: whose transaction s_* is */
);

    reg owner;   /* master granted last */
    reg locked;  /* that master's transaction is still waiting for the slave's ready */

    wire other_req = owner ? m0_valid : m1_valid;

    /* Keep the grant while a transaction is in progress; otherwise prefer
     * the master that did not have it last. */
    wire grant = locked ? owner : (other_req ? !owner : owner);

    always @(posedge clk) begin
        if (!resetn) begin
            owner  <= 1'b0;
            locked <= 1'b0;
        end else begin
            owner  <= grant;
            locked <= s_valid && !s_ready;
        end
    end

    assign s_valid  = grant ? m1_valid : m0_valid;
    assign s_addr   = grant ? m1_addr  : m0_addr;
    assign s_wdata  = grant ? m1_wdata : m0_wdata;
    assign s_wstrb  = grant ? m1_wstrb : m0_wstrb;
    assign s_master = grant;

    assign m1_held  = locked && owner;

    assign m0_ready = s_ready && m0_valid && !grant;
    assign m1_ready = s_ready && m1_valid &&  grant;

endmodule
