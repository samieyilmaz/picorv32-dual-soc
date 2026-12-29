/* Read-only, unified (instruction+data) flash cache: 4-way set-associative,
 * 128 sets x 4 ways x 16 B lines = 8 KB. Sits between soc.v's flash window
 * decode and spimemio, entirely in 21-bit flash-window offset space -- the
 * +2MB bias to physical flash address is applied once, outside this module,
 * at the spimemio port in soc.v. This module never sees or applies it.
 *
 * Read-only: the CPU never writes the flash window, so there are no dirty
 * bits, no write-back path and no coherency logic to worry about -- a line
 * is either absent, or a clean copy of what's in flash.
 *
 * 4-way rather than direct-mapped: a typical loop touches sequential .text
 * while also walking a sequential .rodata table (a jump table, a string,
 * a const array) -- two lines that are simultaneously hot but come from
 * unrelated sections. If those two lines alias to the same set, a
 * direct-mapped cache thrashes on every iteration. Four ways gives enough
 * slack that unrelated hot lines coexist in a set.
 *
 * Address split of the 21-bit flash-window offset `addr`:
 *   addr[1:0]   byte-in-word, ignored -- fills are always whole words
 *   addr[3:2]   word-in-line   (2 bits, 4 words/line)
 *   addr[10:4]  set index      (7 bits, 128 sets)
 *   addr[20:11] tag            (10 bits)
 */

module flash_cache (
    input             clk,
    input             resetn,

    /* CPU side */
    input             valid,
    output            ready,
    input      [20:0] addr,      /* flash-window offset, byte address */
    output     [31:0] rdata,

    /* spimemio side */
    output            sp_valid,
    input             sp_ready,
    output     [20:0] sp_addr,
    input      [31:0] sp_rdata
);

    localparam [1:0] S_IDLE      = 2'd0,
                      S_HIT       = 2'd1,
                      S_FILL      = 2'd2,
                      S_FILL_DONE = 2'd3;

    reg [1:0] state;

    /* Latched on a miss, valid for the duration of the fill. */
    reg [1:0] victim_r;      /* way being filled */
    reg [6:0] set_r;
    reg [9:0] tag_r;
    reg [1:0] req_word_r;    /* word-in-line the CPU actually asked for */
    reg [1:0] fill_word;     /* word-in-line currently being fetched */
    reg [31:0] hold;         /* captured copy of the CPU's requested word */

    /* ---------------- tag / valid / replacement storage ---------------- */

    /* Four separate tag arrays (one per way), read combinationally by set
     * so all four ways can be compared in the same cycle. No reset: they
     * are meaningless while the valid bit is 0, and leaving them unreset
     * lets Vivado map them to LUTRAM instead of ~5000 flip-flops.
     */
    reg [9:0] tag_mem_w0 [0:127];
    reg [9:0] tag_mem_w1 [0:127];
    reg [9:0] tag_mem_w2 [0:127];
    reg [9:0] tag_mem_w3 [0:127];

    /* Valid bits are the only state that must be reset -- everything else
     * is either derived or meaningless until a valid bit says otherwise. */
    reg [3:0] valid_bits [0:127];

    /* Per-set round-robin replacement counter, used only once all four
     * ways in a set are already valid. */
    reg [1:0] rr [0:127];

    integer i;

    /* ---------------- hit detection (combinational) ---------------- */

    wire [6:0] set  = addr[10:4];
    wire [1:0] word = addr[3:2];
    wire [9:0] tag  = addr[20:11];

    wire [9:0] tag_w0 = tag_mem_w0[set];
    wire [9:0] tag_w1 = tag_mem_w1[set];
    wire [9:0] tag_w2 = tag_mem_w2[set];
    wire [9:0] tag_w3 = tag_mem_w3[set];

    wire [3:0] vbits = valid_bits[set];

    wire hit0 = vbits[0] && (tag_w0 == tag);
    wire hit1 = vbits[1] && (tag_w1 == tag);
    wire hit2 = vbits[2] && (tag_w2 == tag);
    wire hit3 = vbits[3] && (tag_w3 == tag);

    wire hit = hit0 || hit1 || hit2 || hit3;

    wire [1:0] hit_way = hit0 ? 2'd0 :
                          hit1 ? 2'd1 :
                          hit2 ? 2'd2 : 2'd3;

    /* Victim choice: fill invalid ways first so a cold cache doesn't evict
     * lines it just fetched; only once all four ways are valid does the
     * round-robin counter pick a way. */
    wire [1:0] victim_way = !vbits[0] ? 2'd0 :
                             !vbits[1] ? 2'd1 :
                             !vbits[2] ? 2'd2 :
                             !vbits[3] ? 2'd3 : rr[set];

    /* ---------------- data array ---------------- */

    /* Flat 2048-entry x 32b array, indexed by {way[1:0], set[6:0], word[1:0]}.
     * One write port (line fill), one registered read port (hit path), no
     * reset on the array -- coded to the same UG901 discipline as bram.v so
     * Vivado infers block RAM rather than distributed LUT RAM.
     */
    reg [31:0] data_mem [0:2047];
    reg [31:0] data_q;

    wire        data_we   = (state == S_FILL) && sp_ready;
    wire [10:0] data_widx = {victim_r, set_r, fill_word};
    wire [31:0] data_wdat = sp_rdata;

    /* Always points at the CPU's requested word/way; only the cycle where
     * S_IDLE sees a hit actually matters -- that's the cycle whose value
     * lands in data_q on the S_IDLE -> S_HIT edge. */
    wire [10:0] data_ridx = {hit_way, set, word};

    always @(posedge clk) begin
        if (data_we) data_mem[data_widx] <= data_wdat;
        data_q <= data_mem[data_ridx];
    end

    /* ---------------- instrumentation ----------------
     * Simulation-only counters for the testbench: one CPU request served
     * from cache, and one completed line fill. They drive no output port,
     * so synthesis trims them entirely.
     */
    reg [31:0] hits;
    reg [31:0] misses;

    /* ---------------- FSM ---------------- */

    always @(posedge clk) begin
        if (!resetn) begin
            state <= S_IDLE;
            for (i = 0; i < 128; i = i + 1) begin
                valid_bits[i] <= 4'b0000;
                rr[i]         <= 2'd0;
            end
            hits   <= 32'd0;
            misses <= 32'd0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (valid && !ready) begin
                        if (hit) begin
                            state <= S_HIT;
                        end else begin
                            victim_r   <= victim_way;
                            set_r      <= set;
                            tag_r      <= tag;
                            req_word_r <= word;
                            fill_word  <= 2'd0;
                            state      <= S_FILL;
                        end
                    end
                end

                S_HIT: begin
                    hits  <= hits + 1'b1;
                    state <= S_IDLE;
                end

                S_FILL: begin
                    /* sp_valid/sp_addr held by the assigns below; advance
                     * only on sp_ready, keeping sp_valid asserted across
                     * all four words so spimemio's rd_addr+4 fast path
                     * stays engaged for words 2-4 of the line. */
                    if (sp_ready) begin
                        if (fill_word == req_word_r)
                            hold <= sp_rdata;

                        if (fill_word == 2'd3) begin
                            case (victim_r)
                                2'd0: tag_mem_w0[set_r] <= tag_r;
                                2'd1: tag_mem_w1[set_r] <= tag_r;
                                2'd2: tag_mem_w2[set_r] <= tag_r;
                                2'd3: tag_mem_w3[set_r] <= tag_r;
                            endcase
                            valid_bits[set_r][victim_r] <= 1'b1;
                            rr[set_r] <= rr[set_r] + 1'b1;
                            misses    <= misses + 1'b1;
                            state     <= S_FILL_DONE;
                        end else begin
                            fill_word <= fill_word + 1'b1;
                        end
                    end
                end

                S_FILL_DONE: begin
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    /* ---------------- outputs ---------------- */

    assign ready = (state == S_HIT) || (state == S_FILL_DONE);
    assign rdata = (state == S_FILL_DONE) ? hold : data_q;

    assign sp_valid = (state == S_FILL);
    assign sp_addr  = {tag_r, set_r, fill_word, 2'b00};

endmodule
