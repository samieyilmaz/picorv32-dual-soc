/* Flash miss arbiter: two tiles' flash_cache miss ports (rtl/flash/flash_cache.v's
 * sp_* side) in front of the one spimemio in the uncore (rtl/soc/soc.v).
 *
 * Each tile has its own private read-only cache; only misses leave the tile,
 * and there is only one flash controller to serve them, so this is where the
 * two caches meet. Hits never come near it -- a tile whose working set is in
 * its cache never waits for the other.
 *
 * What a "request" is here, and why the grant is held across it: a line fill
 * is NOT four independent requests. flash_cache raises sp_valid on entering
 * S_FILL and keeps it high for the whole line, stepping sp_addr through the
 * four words and advancing on each sp_ready beat; sp_valid only drops in
 * S_FILL_DONE, after the fourth beat. Holding sp_valid is deliberate on the
 * cache's side (it keeps spimemio's rd_addr+4 fast path engaged for words
 * 2-4), so the arbiter must treat the whole held sp_valid as one transaction:
 * once a cache is granted, it keeps the grant for as long as its sp_valid
 * stays high, and only a falling sp_valid ends it. Switching masters between
 * beats would not corrupt data -- spimemio's ready compares the address, and
 * the losing cache would simply see sp_ready low -- but it would throw away
 * the sequential fast path for BOTH fills and make each of them pay a full
 * command + address + dummy sequence per word.
 *
 * "Continuing" is told apart from "new" by `busy`: the granted master was
 * requesting in the previous cycle. A cache cannot end one fill and start
 * the next back to back -- it passes through S_FILL_DONE and S_IDLE with
 * sp_valid low in between -- so a sp_valid that is high in two consecutive
 * granted cycles is always the same line fill.
 *
 * Round robin: `owner` remembers the last master granted. When the grant is
 * free (not busy, or the owner has just dropped sp_valid), the OTHER master
 * wins if it is asking; the owner only gets it again when the other is not.
 * So whenever both want the flash, they alternate line by line, and neither
 * can starve the other: the longest a cache ever waits is one line fill of
 * the other's. The grant is decided combinationally, so a request with no
 * competition goes through in the same cycle -- a lone tile (today: tile 0,
 * with tile 1 held in reset) sees exactly the timing it had when its cache
 * was wired straight to spimemio -- and the hand-over after a fill costs no
 * idle cycle either: the cycle the owner drops sp_valid, `hold` is already
 * false and the waiting master is granted.
 *
 * A master that is reset in the middle of a fill (step 2's CORE1_RUN going
 * low under core 1) just drops sp_valid, which ends its grant like a
 * finished fill; spimemio is left with a half-used prefetch it discards on
 * the next address that does not match (its `jump`).
 *
 * sp_rdata is broadcast to both; only the granted master ever sees sp_ready,
 * and flash_cache writes its data array only on sp_ready, so the other one
 * never captures a word meant for someone else.
 */

module arb_flash #(
    parameter integer AW = 21   /* flash-window offset width, rtl/soc/soc.v FLASH_BITS */
) (
    input               clk,
    input               resetn,

    /* master 0 (tile 0's cache) */
    input               m0_valid,
    output              m0_ready,
    input      [AW-1:0] m0_addr,

    /* master 1 (tile 1's cache) */
    input               m1_valid,
    output              m1_ready,
    input      [AW-1:0] m1_addr,

    /* shared read data, from spimemio to both caches */
    output     [31:0]   m_rdata,

    /* toward spimemio */
    output              s_valid,
    input               s_ready,
    output     [AW-1:0] s_addr,
    input      [31:0]   s_rdata
);

    reg owner;  /* last master granted */
    reg busy;   /* that master was requesting last cycle: a fill is in progress */

    wire owner_req = owner ? m1_valid : m0_valid;
    wire other_req = owner ? m0_valid : m1_valid;

    /* Keep the grant while the current fill lasts; otherwise prefer the
     * master that did not have it last. */
    wire hold  = busy && owner_req;
    wire grant = hold ? owner : (other_req ? !owner : owner);

    always @(posedge clk) begin
        if (!resetn) begin
            owner <= 1'b0;
            busy  <= 1'b0;
        end else begin
            owner <= grant;
            busy  <= grant ? m1_valid : m0_valid;
        end
    end

    assign s_valid  = grant ? m1_valid : m0_valid;
    assign s_addr   = grant ? m1_addr  : m0_addr;

    assign m0_ready = s_ready && !grant;
    assign m1_ready = s_ready &&  grant;
    assign m_rdata  = s_rdata;

endmodule
