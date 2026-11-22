/* Plain memory-mapped GPIO output register: WIDTH bits, one word, direct
 * level out to `pins` -- no debounce/edge/IRQ, the output-side counterpart
 * to rtl/gpio_in.v (which is input-only). Two of these are instantiated
 * in soc.v: LED (WIDTH=16, LD0..LD15) and JA_GPIO (WIDTH=2 --
 * a display's DC/RST control pins used to live as extra bits on
 * rtl/spi_master.v's CTRL register, which conflated them with the SPI
 * protocol itself; they are ordinary GPIO, unrelated to CPOL/CPHA/CS, so
 * they live here instead).
 *
 * Registers (word offset in `addr`):
 *
 *   +0x0  OUT      RW   the pins; a write replaces the bits its byte lanes carry
 *   +0x4  OUT_SET  WO   OUT |=  wdata   (reads return OUT)
 *   +0x8  OUT_CLR  WO   OUT &= ~wdata   (reads return OUT)
 *   +0xC  OUT_XOR  WO   OUT ^=  wdata   (reads return OUT)
 *
 * Why the three aliases: OUT is a plain register, so changing one bit of it
 * from software is a read-modify-write (load, modify, store) -- three bus
 * transactions, and if the other core writes a different bit of the same
 * block in between, one of the two changes is lost. With two cores sharing
 * one LED register (docs/dual-core-design.md, "Peripherals") that is a real
 * race, and no lock helps a core that does not know about it. SET, CLR and
 * XOR do the modify in hardware, in the one cycle the bus write is served;
 * two cores changing different bits therefore never undo each other (the two
 * writes are served one after the other by the block's rtl/arb2.v, each
 * applied to the register as it is then). Per-byte wstrb applies to the
 * aliases the same way: only the lanes it enables take part.
 *
 * Bus side is combinational and always ready: no wait states, no read
 * side effects.
 */

module gpio_out #(
    parameter integer WIDTH = 2   /* 1..32 */
) (
    input  wire              clk,
    input  wire              resetn,

    input  wire              sel,     /* mem_valid && block address match */
    input  wire [1:0]        addr,    /* register: 0 OUT, 1 OUT_SET, 2 OUT_CLR, 3 OUT_XOR */
    input  wire [3:0]        wstrb,   /* mem_wstrb; nonzero = write */
    input  wire [31:0]       wdata,
    output reg  [31:0]       rdata,   /* combinational */

    output wire [WIDTH-1:0]  pins
);

    /* Per-byte write enable, replicated to bit granularity -- same
     * byte_mask idea rtl/gpio_in.v uses for its CFG/PEND writes. */
    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};

    reg [WIDTH-1:0] out_reg;
    integer k;

    always @(posedge clk) begin
        if (!resetn) begin
            out_reg <= {WIDTH{1'b0}};
        end else if (sel && |wstrb) begin
            for (k = 0; k < WIDTH; k = k + 1)
                if (byte_mask[k])
                    case (addr)
                        2'd0:    out_reg[k] <= wdata[k];
                        2'd1:    out_reg[k] <= out_reg[k] | wdata[k];
                        2'd2:    out_reg[k] <= out_reg[k] & ~wdata[k];
                        default: out_reg[k] <= out_reg[k] ^ wdata[k];
                    endcase
        end
    end

    assign pins = out_reg;

    always @* begin
        rdata = 32'h0000_0000;
        rdata[WIDTH-1:0] = out_reg;
    end

endmodule
