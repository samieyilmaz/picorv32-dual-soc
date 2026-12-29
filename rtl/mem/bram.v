/* Byte-write-enabled block RAM of WORDS x 32 bits, holding .data/.bss and
 * the stack -- or, as each tile's second instance, the heap. rtl/soc/tile.v sets
 * WORDS from its BRAM_BITS/HEAP_BITS parameters.
 *
 * .text/.rodata now execute in place out of flash_cache/flash and are never
 * copied here; this array only ever holds runtime-writable state. Left
 * uninitialised -- .data init values are copied in by startup code, .bss is
 * cleared, and the stack needs no initial content. Coded to the UG901
 * byte-write template so Vivado infers RAMB36 rather than distributed LUT
 * RAM -- check the synthesis log if utilisation looks wrong.
 */

module bram #(
    parameter integer WORDS = 8192          /* 8192 x 32b = 32 KB */
) (
    input             clk,
    input             sel,       /* valid && block address match (no hold-through handshake: one cycle is enough) */
    input      [31:0] addr,      /* byte address */
    input      [31:0] wdata,
    input      [ 3:0] wstrb,
    output reg [31:0] rdata
);
    localparam integer AW = $clog2(WORDS);

    reg [31:0] mem [0:WORDS-1];

    wire [AW-1:0] widx = addr[AW+1:2];

    always @(posedge clk) begin
        if (sel) begin
            rdata <= mem[widx];             /* read-first */
            if (wstrb[0]) mem[widx][ 7: 0] <= wdata[ 7: 0];
            if (wstrb[1]) mem[widx][15: 8] <= wdata[15: 8];
            if (wstrb[2]) mem[widx][23:16] <= wdata[23:16];
            if (wstrb[3]) mem[widx][31:24] <= wdata[31:24];
        end
    end
endmodule
