/* Inter-processor communication block, base 0x40030000 (rtl/soc/soc.v): the
 * hardware the two cores synchronise and talk through. Register map and
 * rationale: docs/dual-core-design.md, "IPC block" and "Synchronisation".
 *
 *   0x000        CORE_ID      RO   0 or 1: the core making this access
 *   0x100 + 4n   LOCK[n]      R/W  n = 0..15; read = try-acquire, 1 = acquired
 *                                  by this read, 0 = already held (by either
 *                                  core); write (any value) = release
 *   0x140        LOCK_STATUS  RO   bit n = lock n held
 *   0x144        LOCK_OWNER   RO   bit n = core holding lock n (0 while free)
 *   0x148        LOCK_ERR     W1C  bit n = a release by a core not holding lock n
 *   0x200        FIFO_ST      RO,W1C  0 RX_VLD, 1 TX_RDY, 2 TX_OVF (W1C),
 *                                  3 RX_UDF (W1C), 13:8 RX_LVL -- all "mine"
 *   0x204        FIFO_WR      WO   push one word into the OTHER core's RX FIFO
 *   0x208        FIFO_RD      RO   pop one word from MY RX FIFO (0 if empty)
 *   0x20C        FIFO_IE      RW   bit 0: my IRQ 6 enable (RX not empty)
 *   0x300        DB_SET       WO   OR the written mask into the OTHER core's DB_PEND
 *   0x304        DB_PEND      RO,W1C  my pending doorbell bits
 *   0x308        DB_IE        RW   my doorbell mask; IRQ 7 = |(DB_PEND & DB_IE)
 *   0x400        CORE1_ENTRY  RW   core0 writes only: core 1's start address
 *   0x404        CORE1_RUN    RW   core0 writes only: bit 0, 1 = core 1 released;
 *                                  read bit 1 = STOPPING (see "Stopping core 1")
 *   0x408        C1_STATUS    RW   core1 writes only: bit 0 `started`
 *   0x500        IRQ_ROUTE    RW   core0 writes only, frozen by ACCESS_LOCK:
 *                                  bits 1:0 switch, 3:2 button, {core1, core0}
 *   0x600 + 4d   ACCESS[d]    RW   core0 writes only, frozen by ACCESS_LOCK:
 *                                  d = 0..N_DEV-1, bits 1:0 {core1, core0}
 *   0x680        ACCESS_LOCK  RW   core0 writes only: write 1 sets bit 0, sticky
 *                                  until reset
 *
 * One access at a time, and that is the whole synchronisation story: the
 * block sits behind its own rtl/bus/arb2.v, so it serves exactly one bus
 * transaction per cycle, and every transaction completes in the cycle it is
 * granted (ready is a constant 1). A LOCK[n] read therefore tests and sets
 * in one indivisible step -- the two cores can ask in the same cycle, but the
 * arbiter orders them and the second one finds the lock taken -- which is
 * what a CPU without atomic instructions cannot do on its own. The same
 * holds for every read-modify-write in here: a FIFO push and a pop, a
 * DB_SET and a DB_PEND clear, never land in the same cycle. The update
 * equations below are still written "clear, then OR the set in", like
 * rtl/soc/busfault.v's PEND, so they would stay correct if that ever changed.
 *
 * Side effects (a lock taken, a FIFO popped) happen on the cycle the access
 * is presented, which is also its only cycle: with ready constant 1,
 * picorv32's valid is high for exactly one cycle per transaction (see the
 * fault_strobe comment in rtl/soc/tile.v), so nothing here can fire twice.
 *
 * `err` is this block's way of refusing an access, returned with ready to
 * the master that made it: rtl/soc/soc.v ORs it into that tile's ext_unmapped,
 * so the access is acknowledged (a read returns 0, a write changes nothing)
 * and the core's own BUSFAULT records it, exactly like an unmapped address.
 * It is raised for
 *   - an offset in the 4 KB window that is no register -- so an
 *     unimplemented IPC offset faults like an undecoded offset in any other
 *     peripheral slot (rtl/soc/soc.v's exact-size decode), instead of quietly
 *     reading zero;
 *   - a write by core 1 to a core0-only register (CORE1_ENTRY, CORE1_RUN,
 *     IRQ_ROUTE, ACCESS[d], ACCESS_LOCK);
 *   - a write by core 0 to C1_STATUS, the one register only core 1 writes.
 * Reads of the core0-only registers are allowed from both cores; writes to
 * a read-only register (CORE_ID, LOCK_STATUS, LOCK_OWNER, FIFO_RD) and reads
 * of a write-only one (FIFO_WR -> 0, DB_SET -> 0) are ignored without a
 * fault, as in the other peripherals. Writes to ACCESS/IRQ_ROUTE after
 * ACCESS_LOCK are ignored without a fault too: freezing them is the lock's
 * documented purpose, not a bus error.
 *
 * Core 1's side of the block follows core 1's reset. While CORE1_RUN is 0
 *   - no lock can be held by core 1: its locks are released, so a lock
 *     held when core 0 stopped it cannot stay stuck (core 0 itself may not
 *     release it -- a release by the non-owner is refused, see LOCK_ERR);
 *   - C1_STATUS.started reads 0, so core 0 can wait for a restarted core 1
 *     the same way as for the first start;
 *   - an access from core 1 has no effect: picorv32's mem_valid is a
 *     register, so the core can still present one access in the first cycle
 *     its reset is low, and that access must not take a lock the line above
 *     is busy releasing.
 * And the stop itself (core 1 going into reset, see "Stopping core 1" below)
 * also clears core 1's own state -- its RX FIFO, DB_PEND, FIFO_IE, DB_IE and
 * sticky FIFO flags -- once, at that moment, so a restarted core 1 starts
 * from reset values like the rest of its tile. Only at the stop, not for as
 * long as core 1 is held: core 0 may queue words or ring the doorbell for core 1 BEFORE
 * starting it, and those must survive until core 1 runs. Core 0's own RX
 * FIFO (what core 1 sent) is left alone, so core 0 can still drain it.
 *
 * Stopping core 1 (CORE1_RUN <- 0) is not always immediate. If core 1 is stalled
 * inside a shared slave's multi-cycle access -- a UART/SPI/I2C data write
 * waiting for its byte -- putting it into reset would abandon an access the
 * slave has already latched: the byte would still go out, and a core 0 access
 * to that peripheral arriving meanwhile could be acknowledged by the orphaned
 * transfer's completion without its own byte ever being sent
 * (spi_master.v and i2c_master.v start a transfer only from idle and report
 * done for whichever write is waiting). So the stop takes effect only when
 * `c1_idle` -- rtl/soc/soc.v: no shared arbiter is serving core 1 a transaction
 * that has not completed -- is true. Until then CORE1_RUN reads bit 0 = 0,
 * bit 1 = 1 (STOPPING), and rtl/soc/soc.v lets core 1 finish the transaction it
 * has in flight but starts no new one at any shared slave, so the wait is
 * bounded by that one transaction (a byte time, however slow the divider).
 * Everything the stop does (the lines above and below) happens at the moment
 * core 1 actually goes into reset, not at the write. Writing CORE1_RUN <- 1
 * while STOPPING withdraws the request: core 1 was never stopped. Software
 * that restarts core 1 writes 0, waits for STOPPING to clear, then starts it
 * again (fw/sdk/hal/ipc/ipc.h's core1_start does).
 *
 * The two FIFOs are 32 x 32 bits each, written synchronously and read
 * asynchronously -- the shape of 7-series distributed (LUT) RAM, forced with
 * ram_style below: the BRAM is fully budgeted (rtl/soc/soc.v, "CPU tiles"), and
 * 32 deep is the natural depth of a LUT RAM, so it costs no more than 8.
 */

module ipc #(
    /* Number of ACCESS[d] registers: one per peripheral block, numbered as
     * in rtl/soc/soc.v's ACCESS_* list (UART, LED, SW, BTN, SEG7, SPI, SPI1,
     * JA_GPIO, I2C, SPICFG). At most 32 (0x600-0x67C). */
    parameter integer N_DEV = 10
) (
    input              clk,
    input              resetn,

    /* bus side, behind rtl/bus/arb2.v */
    input              valid,
    input              master,     /* arb2's s_master: the core making this access */
    input      [11:0]  addr,       /* offset in the 4 KB window */
    input      [31:0]  wdata,
    input      [ 3:0]  wstrb,
    output             ready,      /* constant 1: every access completes in its first cycle */
    output reg [31:0]  rdata,      /* combinational */
    output             err,        /* with ready: refuse this access (see header) */

    /* core 1's run control, toward rtl/soc/soc.v */
    output             core1_run,
    output             core1_stopping, /* a stop is pending, see "Stopping core 1" */
    input              c1_idle,        /* rtl/soc/soc.v: core 1 has no unfinished shared-slave transaction */
    output     [31:0]  core1_entry,

    /* interrupts, per core: bit 0 = core 0, bit 1 = core 1; levels */
    output     [ 1:0]  irq_fifo,   /* IRQ 6: my RX FIFO not empty, gated by FIFO_IE */
    output     [ 1:0]  irq_db,     /* IRQ 7: |(DB_PEND & DB_IE) */

    /* ownership registers; rtl/soc/soc.v enforces ACCESS (access mask) and routes IRQ 3/4 by IRQ_ROUTE */
    output     [ 3:0]  irq_route,
    output [2*N_DEV-1:0] access,
    output             access_lock
);

    /* ---------------- decode ---------------- */

    wire [9:0] wa = addr[11:2];   /* word offset */
    wire       wr = |wstrb;
    wire       rd = !wr;

    wire [31:0] byte_mask = {{8{wstrb[3]}}, {8{wstrb[2]}}, {8{wstrb[1]}}, {8{wstrb[0]}}};
    wire [31:0] wmask     = wdata & byte_mask;   /* the bits this write actually carries */

    wire hit_core_id   = wa == 10'h000;               /* 0x000 */
    wire hit_lock      = wa[9:4] == 6'h04;            /* 0x100-0x13C */
    wire hit_lock_st   = wa == 10'h050;               /* 0x140 */
    wire hit_lock_own  = wa == 10'h051;               /* 0x144 */
    wire hit_lock_err  = wa == 10'h052;               /* 0x148 */
    wire hit_fifo_st   = wa == 10'h080;               /* 0x200 */
    wire hit_fifo_wr   = wa == 10'h081;               /* 0x204 */
    wire hit_fifo_rd   = wa == 10'h082;               /* 0x208 */
    wire hit_fifo_ie   = wa == 10'h083;               /* 0x20C */
    wire hit_db_set    = wa == 10'h0C0;               /* 0x300 */
    wire hit_db_pend   = wa == 10'h0C1;               /* 0x304 */
    wire hit_db_ie     = wa == 10'h0C2;               /* 0x308 */
    wire hit_c1_entry  = wa == 10'h100;               /* 0x400 */
    wire hit_c1_run    = wa == 10'h101;               /* 0x404 */
    wire hit_c1_status = wa == 10'h102;               /* 0x408 */
    wire hit_irq_route = wa == 10'h140;               /* 0x500 */
    wire hit_access    = wa[9:5] == 5'h0C && wa[4:0] < N_DEV;   /* 0x600 + 4d */
    wire hit_acc_lock  = wa == 10'h1A0;               /* 0x680 */

    wire [3:0] lock_n = wa[3:0];
    wire [4:0] dev_n  = wa[4:0];

    wire hit_any = hit_core_id | hit_lock | hit_lock_st | hit_lock_own | hit_lock_err |
                   hit_fifo_st | hit_fifo_wr | hit_fifo_rd | hit_fifo_ie |
                   hit_db_set | hit_db_pend | hit_db_ie |
                   hit_c1_entry | hit_c1_run | hit_c1_status |
                   hit_irq_route | hit_access | hit_acc_lock;

    wire core0_only = hit_c1_entry | hit_c1_run | hit_irq_route | hit_access | hit_acc_lock;

    wire refuse = !hit_any ||
                  (wr && master && core0_only) ||
                  (wr && !master && hit_c1_status);

    assign ready = 1'b1;
    assign err   = valid && refuse;

    reg run;

    /* `act`: this access takes effect. Refused accesses change nothing, and
     * neither does an access from core 1 while it is held (see header). */
    wire act = valid && !refuse && (!master || run);
    wire w   = act && wr;
    wire r   = act && rd;

    /* ---------------- hardware locks ---------------- */

    reg [15:0] lock_held;
    reg [15:0] lock_owner;   /* meaningful where lock_held */
    reg [15:0] lock_err;

    wire [15:0] lock_bit   = 16'h1 << lock_n;
    wire        mine       = lock_held[lock_n] && (lock_owner[lock_n] == master);
    wire [15:0] acquire    = (r && hit_lock && !lock_held[lock_n]) ? lock_bit : 16'h0;
    wire [15:0] release_ok = (w && hit_lock &&  mine)                ? lock_bit : 16'h0;
    wire [15:0] release_bad= (w && hit_lock && !mine)                ? lock_bit : 16'h0;
    wire [15:0] err_clr    = (w && hit_lock_err) ? wmask[15:0] : 16'h0;

    wire [15:0] owner_next = (lock_owner & ~acquire) | (master ? acquire : 16'h0);
    /* Core 1 holds nothing while it is stopped; owner_next (not the old
     * owner) so that a lock core 0 takes in this very cycle is not freed
     * because a core-1 owner was recorded there before. */
    wire [15:0] c1_drop    = run ? 16'h0 : owner_next;

    always @(posedge clk) begin
        if (!resetn) begin
            lock_held  <= 16'h0;
            lock_owner <= 16'h0;
            lock_err   <= 16'h0;
        end else begin
            lock_held  <= ((lock_held & ~release_ok) | acquire) & ~c1_drop;
            lock_owner <= owner_next;
            lock_err   <= (lock_err & ~err_clr) | release_bad;
        end
    end

    /* ---------------- FIFOs ---------------- */

    /* f01: core 0 -> core 1 (core 1's RX). f10: core 1 -> core 0 (core 0's RX). */
    wire        f01_empty, f01_full, f10_empty, f10_full;
    wire [ 5:0] f01_level, f10_level;
    wire [31:0] f01_rdata, f10_rdata;

    wire push = w && hit_fifo_wr;
    wire pop  = r && hit_fifo_rd;

    /* My RX / the other core's RX, seen from the current master. */
    wire        rx_empty = master ? f01_empty : f10_empty;
    wire        tx_full  = master ? f10_full  : f01_full;
    wire [ 5:0] rx_level = master ? f01_level : f10_level;
    wire [31:0] rx_rdata = master ? f01_rdata : f10_rdata;

    /* The moment core 1 goes into reset -- see "Stopping core 1" in the
     * header. A stop write while core 1 is idle takes effect at once; a
     * pending stop (`stopping`) takes effect in the first idle cycle, unless
     * a RUN <- 1 write in that very cycle withdraws it. */
    reg  stopping;
    wire run_wr  = w && hit_c1_run && byte_mask[0];
    wire stop_wr = run_wr && !wdata[0] && run;
    wire c1_stop = run && c1_idle && (stop_wr || (stopping && !(run_wr && wdata[0])));

    ipc_fifo f01 (
        .clk (clk), .resetn (resetn), .flush (c1_stop),
        .push (push && !master), .wdata (wdata),
        .pop  (pop  &&  master), .rdata (f01_rdata),
        .empty (f01_empty), .full (f01_full), .level (f01_level)
    );

    ipc_fifo f10 (
        .clk (clk), .resetn (resetn), .flush (1'b0),
        .push (push &&  master), .wdata (wdata),
        .pop  (pop  && !master), .rdata (f10_rdata),
        .empty (f10_empty), .full (f10_full), .level (f10_level)
    );

    /* Per core (index = core): sticky TX_OVF / RX_UDF, FIFO_IE. */
    reg [1:0] tx_ovf, rx_udf, fifo_ie;

    wire [1:0] me      = master ? 2'b10 : 2'b01;
    wire [1:0] ovf_set = (push && tx_full)  ? me : 2'b00;
    wire [1:0] udf_set = (pop  && rx_empty) ? me : 2'b00;
    wire [1:0] ovf_clr = (w && hit_fifo_st && wmask[2]) ? me : 2'b00;
    wire [1:0] udf_clr = (w && hit_fifo_st && wmask[3]) ? me : 2'b00;

    always @(posedge clk) begin
        if (!resetn) begin
            tx_ovf  <= 2'b00;
            rx_udf  <= 2'b00;
            fifo_ie <= 2'b00;
        end else begin
            tx_ovf <= (tx_ovf & ~ovf_clr) | ovf_set;
            rx_udf <= (rx_udf & ~udf_clr) | udf_set;
            if (w && hit_fifo_ie && byte_mask[0])
                fifo_ie[master] <= wdata[0];
            if (c1_stop) begin
                tx_ovf[1]  <= 1'b0;
                rx_udf[1]  <= 1'b0;
                fifo_ie[1] <= 1'b0;
            end
        end
    end

    assign irq_fifo = {fifo_ie[1] && !f01_empty, fifo_ie[0] && !f10_empty};

    /* ---------------- doorbell ---------------- */

    reg [31:0] db_pend0, db_pend1, db_ie0, db_ie1;

    wire [31:0] set_to0 = (w && hit_db_set  &&  master) ? wmask : 32'h0;   /* core 1 rings core 0 */
    wire [31:0] set_to1 = (w && hit_db_set  && !master) ? wmask : 32'h0;   /* core 0 rings core 1 */
    wire [31:0] clr0    = (w && hit_db_pend && !master) ? wmask : 32'h0;
    wire [31:0] clr1    = (w && hit_db_pend &&  master) ? wmask : 32'h0;

    integer k;

    always @(posedge clk) begin
        if (!resetn) begin
            db_pend0 <= 32'h0;
            db_pend1 <= 32'h0;
            db_ie0   <= 32'h0;
            db_ie1   <= 32'h0;
        end else begin
            /* clear first, then OR the set in: a set is never lost to a clear.
             * The one exception is the stop itself: c1_stop can fire on the
             * cycle a pending stop meets core 1's last in-flight transaction
             * -- a cycle core 0 is otherwise free to be granted a DB_SET or
             * FIFO_WR at this very block -- so the stop clears only what
             * core 1's own state held and keeps a set landing in that exact
             * cycle, per the "words and doorbells sent while core 1 is held
             * survive until it runs" rule above. */
            db_pend0 <= (db_pend0 & ~clr0) | set_to0;
            db_pend1 <= c1_stop ? set_to1 : ((db_pend1 & ~clr1) | set_to1);
            if (w && hit_db_ie)
                for (k = 0; k < 32; k = k + 1)
                    if (byte_mask[k]) begin
                        if (master) db_ie1[k] <= wdata[k];
                        else        db_ie0[k] <= wdata[k];
                    end
            if (c1_stop) db_ie1 <= 32'h0;
        end
    end

    assign irq_db = {|(db_pend1 & db_ie1), |(db_pend0 & db_ie0)};

    /* ---------------- core 1 run control ---------------- */

    /* CORE1_RUN drives tile 1's reset (rtl/soc/soc.v: core1_resetn = resetn &&
     * CORE1_RUN), after the stop handshake described in the header. Tile 1's
     * reset vector is its own stub in the boot ROM (fw/boot/trampoline.S:
     * set C1_STATUS.started, jump to CORE1_ENTRY), so a released core 1 never
     * runs the bootloader. */
    reg [31:0] c1_entry;
    reg        started;
    reg [ 3:0] route;
    reg [2*N_DEV-1:0] acc;
    reg        acc_lock;

    integer d;

    always @(posedge clk) begin
        if (!resetn) begin
            run      <= 1'b0;
            stopping <= 1'b0;
            c1_entry <= 32'h0;
            started  <= 1'b0;
            route    <= 4'b0101;             /* switch and button to core 0 */
            acc      <= {N_DEV{2'b01}};      /* every peripheral: core 0 only */
            acc_lock <= 1'b0;
        end else begin
            if (c1_stop) begin
                run      <= 1'b0;
                stopping <= 1'b0;
            end else if (stop_wr)
                stopping <= 1'b1;          /* core 1 busy: stop when idle */
            if (run_wr && wdata[0]) begin
                run      <= 1'b1;
                stopping <= 1'b0;          /* also withdraws a pending stop */
            end
            if (w && hit_c1_entry)
                for (k = 0; k < 32; k = k + 1)
                    if (byte_mask[k]) c1_entry[k] <= wdata[k];

            /* Set by core 1's start-up stub; 0 whenever core 1 is held. */
            if (!run)
                started <= 1'b0;
            else if (w && hit_c1_status && byte_mask[0])
                started <= wdata[0];

            if (w && hit_irq_route && byte_mask[0] && !acc_lock)
                route <= wdata[3:0];
            if (w && hit_access && byte_mask[0] && !acc_lock)
                for (d = 0; d < N_DEV; d = d + 1)
                    if (dev_n == d) acc[2*d +: 2] <= wdata[1:0];
            if (w && hit_acc_lock && byte_mask[0] && wdata[0])
                acc_lock <= 1'b1;
        end
    end

    assign core1_run      = run;
    assign core1_stopping = stopping;
    assign core1_entry = c1_entry;
    assign irq_route   = route;
    assign access      = acc;
    assign access_lock = acc_lock;

    /* ---------------- reads ---------------- */

    always @* begin
        rdata = 32'h0000_0000;
        if (valid && !refuse) begin
            case (1'b1)
                hit_core_id:   rdata = {31'b0, master};
                hit_lock:      rdata = {31'b0, |acquire};
                hit_lock_st:   rdata = {16'b0, lock_held};
                hit_lock_own:  rdata = {16'b0, lock_owner & lock_held};
                hit_lock_err:  rdata = {16'b0, lock_err};
                hit_fifo_st:   rdata = {18'b0, rx_level, 4'b0,
                                        master ? rx_udf[1] : rx_udf[0],
                                        master ? tx_ovf[1] : tx_ovf[0],
                                        !tx_full, !rx_empty};
                hit_fifo_rd:   rdata = rx_empty ? 32'h0 : rx_rdata;
                hit_fifo_ie:   rdata = {31'b0, fifo_ie[master]};
                hit_db_pend:   rdata = master ? db_pend1 : db_pend0;
                hit_db_ie:     rdata = master ? db_ie1 : db_ie0;
                hit_c1_entry:  rdata = c1_entry;
                hit_c1_run:    rdata = {30'b0, stopping, run && !stopping};
                hit_c1_status: rdata = {31'b0, started};
                hit_irq_route: rdata = {28'b0, route};
                hit_access:    rdata = {30'b0, acc[2*dev_n +: 2]};
                hit_acc_lock:  rdata = {31'b0, acc_lock};
                default: ;     /* FIFO_WR, DB_SET: write-only, read 0 */
            endcase
        end
    end

endmodule

/* One 32 x 32-bit FIFO of the IPC block. Synchronous write, asynchronous
 * read of the head word -- distributed RAM, never BRAM (see ipc's header).
 * A push while full and a pop while empty are dropped here; the IPC block
 * records them in its sticky TX_OVF / RX_UDF bits. `flush` empties it --
 * except a push landing on the flush cycle itself, which survives as the
 * FIFO's single entry (it is the other core's hand-over, see ipc.v). */
module ipc_fifo (
    input             clk,
    input             resetn,
    input             flush,
    input             push,
    input      [31:0] wdata,
    input             pop,
    output     [31:0] rdata,
    output            empty,
    output            full,
    output     [ 5:0] level
);
    (* ram_style = "distributed" *)
    reg [31:0] mem [0:31];
    reg [ 4:0] wp, rp;
    reg [ 5:0] cnt;

    wire do_push = push && !full;
    wire do_pop  = pop  && !empty;

    always @(posedge clk)
        if (do_push) mem[flush ? 5'd0 : wp] <= wdata;

    always @(posedge clk) begin
        if (!resetn) begin
            wp  <= 5'd0;
            rp  <= 5'd0;
            cnt <= 6'd0;
        end else if (flush) begin
            /* A push landing on the flush cycle survives it: the flush
             * clears the held core's OWN state, while the push is the
             * other core handing a word over -- dropping it would violate
             * ipc.v's "sent while held survives until it runs" rule, and
             * silently (the FIFO was not full). The word becomes the one
             * entry of the freshly emptied FIFO. */
            if (do_push) begin
                wp  <= 5'd1;
                rp  <= 5'd0;
                cnt <= 6'd1;
            end else begin
                wp  <= 5'd0;
                rp  <= 5'd0;
                cnt <= 6'd0;
            end
        end else begin
            if (do_push) wp <= wp + 5'd1;
            if (do_pop)  rp <= rp + 5'd1;
            cnt <= cnt + {5'd0, do_push} - {5'd0, do_pop};
        end
    end

    assign rdata = mem[rp];
    assign empty = cnt == 6'd0;
    assign full  = cnt == 6'd32;
    assign level = cnt;
endmodule
