/* CPU tile: one picorv32 plus everything that is private to it -- main BRAM,
 * heap BRAM, the read-only flash cache and the BUSFAULT recorder -- and the
 * tile's local address decode. rtl/soc/soc.v (the uncore) instantiates it twice,
 * as tile0 (core 0) and tile1 (core 1).
 *
 * Tile-owned regions (CPU addresses; the full map is in rtl/soc/soc.v's header):
 *
 *   0x08000000-0x081FFFFF  flash window, RO  read through flash_cache; a miss goes
 *                                            out on the sp_* port to the uncore's
 *                                            miss arbiter and flash controller
 *   0x20000000-...         BRAM              IRQ header/.itcm, .data/.bss/stack;
 *                                            2**BRAM_BITS bytes (parameter)
 *   0x30000000-...         HEAP BRAM         heap only; 2**HEAP_BITS bytes
 *                                            (parameter)
 *   0xE000ED00             BUSFAULT          first unmapped bus access, IRQ 5
 *                                            (rtl/soc/busfault.v)
 *
 * Every other address goes out unchanged on the ext_* port, a plain
 * picorv32-style valid/ready bus: ext_valid is the core's mem_valid with the
 * tile-owned regions masked off, and ext_ready/ext_rdata come back into the
 * core's mem_ready/mem_rdata combinationally -- no register in between, so an
 * access the uncore serves takes exactly the cycles it took when everything
 * was one module.
 *
 * The decode is split, but the unmapped catch-all is still one decision:
 * only the uncore knows whether an address that left the tile hit anything,
 * so it computes unmapped_sel for its own slaves, acknowledges the access
 * itself (ready = 1, rdata = 0, a write is dropped), and reports the miss
 * back on ext_unmapped. The tile does not keep a second copy of the uncore's
 * table. Recording, on the other hand, stays here: BUSFAULT belongs to the
 * core that made the access (each tile has its own), and only the tile has
 * mem_instr, so the tile qualifies ext_unmapped with its own handshake and
 * feeds busfault.v exactly as before. Nothing in
 * the tile itself can miss -- every address it does not own is forwarded --
 * so ext_unmapped is the only source of a fault.
 *
 * ext_unmapped also carries a refusal: a shared slave that rejects an access
 * it does not allow -- today the IPC block, for core 1 writing a core0-only
 * register or anyone touching an offset that is no register (rtl/soc/ipc.v) --
 * has the uncore acknowledge it like an unmapped one, read 0 / write
 * dropped, with ext_unmapped high. To the core and its BUSFAULT that is the
 * same event, "this access went nowhere", recorded with its address and
 * kind, which is what software needs to find the bad access; a separate
 * "refused" flag would add a port and a BUSFAULT bit for no new
 * information. The later peripheral access mask uses the same path.
 *
 * The tile's regions are exact-size decodes for the same reason as the
 * uncore's: an out-of-bounds access must fall into unmapped_sel, not alias
 * back into real memory. Here that falls out by construction -- anything
 * outside them is forwarded, and the uncore claims none of these addresses.
 *
 * The two BRAM sizes are parameters (BRAM_BITS, HEAP_BITS) rather than fixed
 * here, because the uncore holds two tiles and both have to fit, together
 * with the boot ROM and the mailbox RAM, in the device's 50 RAMB36: the
 * uncore picks each tile's sizes (see "CPU tiles" in rtl/soc/soc.v for the
 * budget), and the firmware's linker script must match core 0's.
 */

module tile #(
    /* The three addresses the core boots/vectors/stacks from, named once so
     * the picorv32 instantiation below and the elaboration guards further
     * down cannot drift apart: both read these, so an edit to one is either
     * mirrored or caught. PROGADDR_RESET points into the boot ROM, which is
     * an uncore slave, so its guard lives in rtl/soc/soc.v (which passes the
     * value in); PROGADDR_IRQ and STACKADDR point into this tile's own BRAM
     * and are guarded here. */
    parameter [31:0] PROGADDR_RESET = 32'h1FFF_0000,
    parameter [31:0] PROGADDR_IRQ   = 32'h2000_0080,
    parameter [31:0] STACKADDR      = 32'h2000_8000,
    /* Sizes of the two private BRAMs, log2(bytes) like every BITS in the
     * decode tables. They set both the exact-size decode below and the depth
     * of the rtl/mem/bram.v instance behind it, so the two cannot disagree.
     * STACKADDR must stay the top of the BRAM region (guarded below), so a
     * caller that changes BRAM_BITS passes a matching STACKADDR too. */
    parameter integer BRAM_BITS     = 15,  /* 32 KB */
    parameter integer HEAP_BITS     = 15   /* 32 KB */
) (
    input         clk,
    input         resetn,

    /* Halts the core when software trips it: picorv32 parks with trap set,
     * and the uncore ORs all tiles' traps onto the board's LEDs
     * (board/basys3/top.v) so a hang is visible without a UART. */
    output        trap,

    /* IRQ lines from the uncore: bits 3 (SWITCH) and 4 (BUTTON), routed
     * per source by IPC's IRQ_ROUTE (both lines' reset default is core 0;
     * rtl/soc/soc.v gates them per tile), and bits 6 (IPC: my RX FIFO not
     * empty) and 7 (IPC: doorbell), driven into both tiles; bits [31:8] are
     * the hook for future uncore sources. Bits [2:0] are core-internal and
     * bit 5 is this tile's own BUSFAULT, so those four are ignored here
     * rather than ORed in -- see cpu_irq. */
    input  [31:0] ext_irq,

    /* Port to the uncore: every access the tile does not own. */
    output        ext_valid,
    input         ext_ready,
    output [31:0] ext_addr,
    output [31:0] ext_wdata,
    output [ 3:0] ext_wstrb,
    input  [31:0] ext_rdata,
    input         ext_unmapped,  /* combinational, with ext_ready: this access hit no uncore slave, or was refused by one */

    /* flash_cache's miss port, toward the uncore's flash miss arbiter
     * (rtl/bus/arb_flash.v) and the spimemio behind it. sp_addr is the offset
     * inside the 2 MB flash window; the uncore adds FLASH_PHYS_BASE. */
    output        sp_valid,
    input         sp_ready,
    output [20:0] sp_addr,
    input  [31:0] sp_rdata
);

    /* ---------------- address map ---------------- */

    /* One region compare for the whole map: true when `addr` lies inside the
     * naturally-aligned region of 2**bits bytes starting at `base`. Both base
     * and bits are elaboration-time constants, so this folds to the same
     * handful of address-bit comparisons the hand-written slices were. */
    function automatic in_region;
        input [31:0] addr;
        input [31:0] base;
        input integer bits;
        begin
            in_region = (addr >> bits) == (base >> bits);
        end
    endfunction

    /* Base/size for the tile-owned regions, log2(bytes) as in rtl/soc/soc.v's
     * table, which holds the rest of the map. picorv_soc.h's copy of these
     * values must be kept in sync by hand. FLASH_BITS must match sp_addr's
     * width above and rtl/soc/soc.v's own FLASH_BITS. The BRAM and heap sizes
     * are the BRAM_BITS/HEAP_BITS parameters above; only their bases are
     * fixed here. */
    localparam [31:0] FLASH_BASE    = 32'h0800_0000;  localparam integer FLASH_BITS    = 21;  /*  2 MB  */
    localparam [31:0] BRAM_BASE     = 32'h2000_0000;  /* 2**BRAM_BITS bytes */
    localparam [31:0] HEAP_BASE     = 32'h3000_0000;  /* 2**HEAP_BITS bytes */
    localparam [31:0] BUSFAULT_BASE = 32'hE000_ED00;  localparam integer BUSFAULT_BITS =  4;  /* 16 B   */

    /* ---------------- CPU ---------------- */

    wire        mem_valid;
    wire        mem_instr;
    reg         mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [ 3:0] mem_wstrb;
    reg  [31:0] mem_rdata;

    /* Bits [2:0] are core-internal (timer / fault / bus error) and are never
     * driven here. Bit 3 is SWITCH's irq (|PEND), bit 4 is BUTTON's, both
     * from the uncore on ext_irq; bit 5 is this tile's BUSFAULT
     * (rtl/soc/busfault.v: |PEND there too); all three are levels that a PEND
     * write clears, never one-cycle pulses -- see the note on lost events in
     * the dispatcher. Bits [31:6] pass through from ext_irq: 6 and 7 are the
     * IPC block's (rtl/soc/ipc.v), levels too, falling once the RX FIFO is
     * drained or DB_PEND cleared; the rest are tied off -- the hook for
     * future peripheral sources. */
    wire        busfault_irq;
    wire [31:0] cpu_irq = {ext_irq[31:6], busfault_irq, ext_irq[4:3], 3'b0};

    picorv32 #(
        .PROGADDR_RESET   (PROGADDR_RESET),  /* boot ROM; the trampoline jumps to the app's .boot at 0x0800_1000 */
        .PROGADDR_IRQ     (PROGADDR_IRQ),    /* .itcm in BRAM; must match fw/sdk/picorv32/picorv_soc.ld */
        .STACKADDR        (STACKADDR),       /* top of BRAM; Reset_Handler sets sp too */
        .BARREL_SHIFTER   (1),
        .COMPRESSED_ISA   (0),
        /* Partial-product multiplier; Vivado will likely map this to DSP48
         * slices -- first DSP usage in this design, previously always 0.
         * ENABLE_MUL is left off: picorv32.v's mul generate block checks
         * ENABLE_FAST_MUL first (picorv32.v:272-306), so ENABLE_MUL would
         * never be evaluated here anyway. */
        .ENABLE_FAST_MUL  (1),
        .ENABLE_DIV       (1),  /* serial divider, no DSP cost */
        .ENABLE_IRQ       (1),  /* vectored IRQ support */
        .ENABLE_IRQ_QREGS (1),  /* q0/q1 instead of clobbering gp/tp */
        .ENABLE_IRQ_TIMER (1),  /* free cycle-countdown timer on IRQ 0 */
        .ENABLE_COUNTERS  (1),
        .ENABLE_COUNTERS64(0),
        .CATCH_MISALIGN   (1),  /* with ENABLE_IRQ: misalign faults as IRQ 2 */
        .CATCH_ILLINSN    (1),  /* with ENABLE_IRQ: illegal insn faults as IRQ 1 */
        /* Bits 0-2 (timer/ebreak/buserror) are one-cycle events and must stay
         * latched (the default). Bits 3-31 are external IRQ lines and are
         * level-sensitive (SWITCH/BUTTON's irq = |PEND): with the default
         * all-ones latching, the core ORs the still-high line back into
         * irq_pending on the very cycle it enters the handler (picorv32.v
         * :1512-1516,:1915-1920), before the handler has cleared PEND, so
         * after retirq it dispatches once more for a source the handler
         * already serviced -- one spurious interrupt per event. Unlatching
         * bits 3-31 makes irq_pending track the live level instead, so it
         * drops out on its own once PEND is cleared. */
        .LATCHED_IRQ      (32'h0000_0007)
    ) cpu (
        .clk       (clk),
        .resetn    (resetn),
        .trap      (trap),
        .mem_valid (mem_valid),
        .mem_instr (mem_instr),
        .mem_ready (mem_ready),
        .mem_addr  (mem_addr),
        .mem_wdata (mem_wdata),
        .mem_wstrb (mem_wstrb),
        .mem_rdata (mem_rdata),
        .irq       (cpu_irq)
    );

    wire is_write = |mem_wstrb;

    /* The two picorv32 parameters that point into this tile's BRAM are
     * addresses INTO the regions in the decode table, so an edit to one that
     * is not mirrored in the other is the failure this design cannot
     * survive: the core would vector or stack into the unmapped catch-all
     * and read zeros forever. picorv_soc.ld asserts its own layout, but
     * nothing on the firmware side ties PROGADDR_IRQ to the app ELF any more
     * (that used to be a mechanical check-irq target); this elaboration-time
     * guard is what still ties it to the region here. PROGADDR_RESET's
     * counterpart is in rtl/soc/soc.v, next to the boot ROM region it checks. */
    initial begin
        if (!in_region(PROGADDR_IRQ, BRAM_BASE, BRAM_BITS))
            $error("tile: PROGADDR_IRQ (0x%08h) is outside the BRAM region (0x%08h, %0d bits)",
                   PROGADDR_IRQ, BRAM_BASE, BRAM_BITS);
        if (STACKADDR != BRAM_BASE + (32'h1 << BRAM_BITS))
            $error("tile: STACKADDR (0x%08h) is not the top of the BRAM region (0x%08h)",
                   STACKADDR, BRAM_BASE + (32'h1 << BRAM_BITS));
        /* The firmware pins .data at BRAM_BASE + 0x1000, above the 4 KB IRQ
         * header (picorv_soc.ld), so a BRAM of 4 KB or less leaves no room
         * for anything but the header; and neither region may grow into the
         * next base 256 MB up, where in_region() would start matching
         * addresses that belong to someone else. */
        if (BRAM_BITS <= 12 || BRAM_BITS > 28)
            $error("tile: BRAM_BITS (%0d) must be 13..28", BRAM_BITS);
        if (HEAP_BITS < 2 || HEAP_BITS > 28)
            $error("tile: HEAP_BITS (%0d) must be 2..28", HEAP_BITS);
    end

    /* ---------------- address decode ---------------- */

    wire bram_sel     = mem_valid && in_region(mem_addr, BRAM_BASE,     BRAM_BITS);
    wire heap_sel     = mem_valid && in_region(mem_addr, HEAP_BASE,     HEAP_BITS);
    wire flash_sel    = mem_valid && in_region(mem_addr, FLASH_BASE,    FLASH_BITS);
    wire busfault_sel = mem_valid && in_region(mem_addr, BUSFAULT_BASE, BUSFAULT_BITS);

    /* Everything the tile does not own goes to the uncore -- including
     * addresses nobody owns, which the uncore acknowledges and flags on
     * ext_unmapped (see the file header).
     *
     * busfault_sel MUST be in this exclusion list: without it, reading the
     * fault recorder's own registers would go out to the uncore, hit
     * nothing there and itself fault. */
    wire ext_sel = mem_valid && !bram_sel && !heap_sel && !flash_sel && !busfault_sel;

    assign ext_valid = ext_sel;
    assign ext_addr  = mem_addr;
    assign ext_wdata = mem_wdata;
    assign ext_wstrb = mem_wstrb;

    /* Anything unmapped is still acknowledged (by the uncore, ext_ready = 1).
     * Without this a stray access stalls the core forever and looks
     * identical to a dead clock. This is the same set of addresses the
     * single-module decode called unmapped_sel: not a tile region, and no
     * uncore slave either. */
    wire unmapped_sel = ext_sel && ext_unmapped;

    /* ---------------- BRAM ---------------- */

    wire [31:0] bram_rdata;
    reg         bram_ready;

    bram #(.WORDS(1 << (BRAM_BITS - 2))) ram (
        .clk   (clk),
        .sel   (bram_sel),
        .addr  (mem_addr),
        .wdata (mem_wdata),
        .wstrb (mem_wstrb),
        .rdata (bram_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) bram_ready <= 1'b0;
        else         bram_ready <= bram_sel && !bram_ready;
    end

    /* ---------------- heap BRAM ---------------- */

    /* A second, independent rtl/mem/bram.v instance dedicated to the heap
     * (fw/sdk/picorv32/picorv_soc.ld: HEAP region, _heap_start/
     * _heap_end). Deliberately its own BRAM rather than space carved out of
     * the main one above: a runaway allocator can only run into its own
     * region's unmapped_sel/BUSFAULT, never into .data/.bss/stack. */
    wire [31:0] heap_rdata;
    reg         heap_ready;

    bram #(.WORDS(1 << (HEAP_BITS - 2))) heap_ram (
        .clk   (clk),
        .sel   (heap_sel),
        .addr  (mem_addr),
        .wdata (mem_wdata),
        .wstrb (mem_wstrb),
        .rdata (heap_rdata)
    );

    always @(posedge clk) begin
        if (!resetn) heap_ready <= 1'b0;
        else         heap_ready <= heap_sel && !heap_ready;
    end

    /* ---------------- QSPI flash window (read-only, cached) ---------------- */

    /* Reads go to the cache, which fetches from the controller on a miss;
     * writes into the flash window are dropped but still acknowledged, so a
     * stray store cannot hang the core. The cache never sees writes. The
     * controller itself (spimemio) is shared and lives in the uncore: only
     * the miss port leaves the tile, and meets the other tile's at the
     * uncore's miss arbiter (rtl/bus/arb_flash.v). */
    wire        flash_rd = flash_sel && !is_write;
    wire        flash_ready;
    wire [31:0] flash_rdata;

    flash_cache fcache (
        .clk     (clk),
        .resetn  (resetn),

        .valid   (flash_rd),
        .ready   (flash_ready),
        .addr    (mem_addr[20:0]),
        .rdata   (flash_rdata),

        .sp_valid (sp_valid),
        .sp_ready (sp_ready),
        .sp_addr  (sp_addr),
        .sp_rdata (sp_rdata)
    );

    /* ---------------- bus fault recorder ---------------- */

    /* The strobe busfault.v latches on. Qualified with the tile's own
     * mem_ready -- combinational, from the case statement below, despite
     * being declared `reg` -- rather than the raw unmapped_sel decode, so it
     * fires on the cycle the faulting transfer actually retires: the general
     * condition for "this transaction is done" on this bus is mem_valid &&
     * mem_ready, and that is exactly what this is (unmapped_sel already
     * implies mem_valid).
     *
     * On the unmapped path mem_ready is ext_ready, which the uncore drives
     * as a constant 1 for an unmapped address, so there this reduces to
     * unmapped_sel itself. A refusal by the IPC block, on the other hand,
     * comes after that slave's arbiter: the core may wait some cycles for
     * its turn, and the uncore raises ext_unmapped only together with the
     * ext_ready of the access it refuses. So the qualification is what
     * keeps the strobe on the retiring cycle in both cases.
     *
     * Why that is exactly one cycle, not "probably" one cycle: picorv32's
     * mem_valid is a registered output (rtl/vendor/picorv32.v, `output reg
     * mem_valid`), set going into a transfer and cleared synchronously the
     * cycle mem_xfer = mem_valid && mem_ready is observed true
     * (picorv32.v:570,607,625) -- never combinationally, never held an
     * extra cycle "just in case". mem_addr is likewise only updated at the
     * start of a transfer (mem_la_read/mem_la_write), so it cannot change
     * out from under an outstanding one. However many cycles the core
     * waits before it (an arbiter turn), mem_valid && mem_ready for THIS
     * transaction can be true for one cycle at most: the very cycle it
     * first goes true, mem_valid is scheduled to drop on the next posedge.
     * There is no second ready cycle for the core to sit in.
     * sim/soc/tb_busfault.v proves the consequence directly: a single faulting
     * access leaves PEND[1] (overflow) clear. */
    wire fault_strobe = unmapped_sel && mem_ready;
    wire [31:0] busfault_rdata;

    busfault faultrec (
        .clk            (clk),
        .resetn         (resetn),

        .fault          (fault_strobe),
        .fault_addr     (mem_addr),
        .fault_is_write (is_write),
        .fault_is_instr (mem_instr),

        .sel    (busfault_sel),
        .addr   (mem_addr[3:0]),
        .wstrb  (mem_wstrb),
        .wdata  (mem_wdata),
        .rdata  (busfault_rdata),
        .irq    (busfault_irq)
    );

    /* ---------------- read mux / handshake ---------------- */

    always @* begin
        mem_ready = 1'b0;
        mem_rdata = 32'h0000_0000;

        case (1'b1)
            bram_ready: begin
                mem_ready = 1'b1;
                mem_rdata = bram_rdata;
            end
            heap_ready: begin
                mem_ready = 1'b1;
                mem_rdata = heap_rdata;
            end
            flash_sel: begin
                /* writes are acked immediately, reads wait on the controller */
                mem_ready = is_write ? 1'b1 : flash_ready;
                mem_rdata = flash_rdata;
            end
            busfault_sel: begin
                mem_ready = 1'b1;
                mem_rdata = busfault_rdata;
            end
            ext_sel: begin
                /* the uncore's own read mux, including its unmapped case
                 * (ready 1, rdata 0) */
                mem_ready = ext_ready;
                mem_rdata = ext_rdata;
            end
            default: ;
        endcase
    end

endmodule
