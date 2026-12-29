/* 8 KB read-only boot ROM: the bootloader that runs first on every reset,
 * before jumping into the app's .boot in flash, and core 1's start-up stub
 * (fw/boot/trampoline.S, its own reset vector) -- see the memory map
 * comment in rtl/soc/soc.v.
 *
 * Two independent read ports, one per tile, on one array: port 0 is tile 0's,
 * port 1 tile 1's, so neither core ever waits for the other's fetch and the
 * boot ROM needs no arbiter (rtl/soc/soc.v gives the other shared slaves one;
 * this one is read-only, so there is nothing to serialise). Each port is a
 * registered read like the single-port ROM it replaces. Coded as two
 * synchronous read ports on one memory, so a block RAM's two ports can serve
 * them without duplicating the array; with the ~40-word image it holds today
 * synthesis uses distributed logic instead.
 *
 * No write port at all, and BOOTROM_INIT is a $readmemh word file, one 32-bit
 * hex value per line; left empty, the ROM stays uninitialised (only useful
 * for elaboration-only checks, never for a real bitstream or simulation).
 */

module bootrom #(
    parameter BOOTROM_INIT = ""      /* $readmemh image path, or "" */
) (
    input             clk,

    input             sel0,          /* tile 0's port */
    input      [31:0] addr0,         /* byte address */
    output reg [31:0] rdata0,

    input             sel1,          /* tile 1's port */
    input      [31:0] addr1,         /* byte address */
    output reg [31:0] rdata1
);
    reg [31:0] mem [0:2047];         /* 2048 x 32b = 8 KB */

    initial if (BOOTROM_INIT != "") $readmemh(BOOTROM_INIT, mem);

    always @(posedge clk)
        if (sel0) rdata0 <= mem[addr0[12:2]];

    always @(posedge clk)
        if (sel1) rdata1 <= mem[addr1[12:2]];
endmodule
