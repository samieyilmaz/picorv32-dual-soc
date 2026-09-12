/* 8 KB read-only boot ROM: the bootloader that runs first on every reset,
 * before jumping into the app's .boot in flash (see the memory map comment
 * in rtl/soc.v).
 *
 * Registered read, no write port at all -- coded so Vivado infers block ROM
 * (RAMB36E1) rather than LUTs; check the synthesis log if utilisation looks
 * wrong. BOOTROM_INIT is a $readmemh word file, one 32-bit hex value per
 * line; left empty, the ROM stays uninitialised (only useful for
 * elaboration-only checks, never for a real bitstream or simulation).
 */

module bootrom #(
    parameter BOOTROM_INIT = ""      /* $readmemh image path, or "" */
) (
    input             clk,
    input             sel,
    input      [31:0] addr,          /* byte address */
    output reg [31:0] rdata
);
    reg [31:0] mem [0:2047];         /* 2048 x 32b = 8 KB */

    initial if (BOOTROM_INIT != "") $readmemh(BOOTROM_INIT, mem);

    always @(posedge clk)
        if (sel) rdata <= mem[addr[12:2]];
endmodule
