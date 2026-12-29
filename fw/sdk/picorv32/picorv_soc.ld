/* PicoRV32 QSPI execute-in-place, Digilent Basys 3
 *
 * Memory map (addresses must match rtl/soc/soc.v) -- see the header comment
 * in rtl/soc/soc.v for the full table and its rationale.
 *
 *   Nothing at all is decoded below the flash window in rtl/soc/soc.v, so the
 *   bottom 128 MB (0x00000000 .. 0x07FFFFFF) is a NULL guard band.
 *
 *   BRAM 0x20000000 .. 0x20000FFF: 4 KB interrupt header, shadowed.
 *     .isr_vector  VMA 0x20000000 -- 32-word jump table the dispatcher
 *                  vectors through (_sivt/_eivt bound it).
 *     .itcm        VMA 0x20000080 == PROGADDR_IRQ -- IRQ entry stub
 *                  (.itcm.entry, placed first) plus __RAMFUNC code that
 *                  must run from BRAM while the flash pipeline drains.
 *     Both have their VMA in BRAM (so the CPU enters them directly) but
 *     their LMA in flash (AT > FLASH), laid out contiguously behind the
 *     table starting at _ivt_load_start -- Reset_Handler copies table +
 *     stub into BRAM with one loop before enabling IRQs.
 *
 *   .data/.bss are copied/zeroed into BRAM above the header (.data pinned
 *     at 0x20001000). A dedicated 1 KB IRQ stack is reserved at the end of
 *     .bss, beyond _ebss so Reset_Handler's zero loop skips it; the asm
 *     stub loads _irq_stack_top into sp.
 *
 *   FLASH 0x08001000 == APP_ENTRY_ADDR: .boot pinned here, then .text and
 *     .rodata execute in place (VMA == LMA) through the read-only cache --
 *     flash is never copied for code except the shadowed header. .data is
 *     copied down into BRAM (VMA in BRAM, LMA in flash via AT>), .bss is
 *     zeroed there. .itcm must precede .boot/.text in SECTIONS so the
 *     flash region allocator emits the shadow header image first, ahead
 *     of the XIP code.
 *
 *     Note this is the APP's entry, not the CPU's reset vector: since the
 *     boot ROM landed, PROGADDR_RESET points at 0x1FFF0000 (fw/boot/
 *     trampoline.ld), and the trampoline the hardware bootloader releases
 *     core 0 into jumps here.
 *
 *   HEAP 0x30000000 .. 0x30007FFF: a second, independent rtl/mem/bram.v
 *     instance (32 KB), dedicated to the heap and nothing else -- no code,
 *     .data, .bss or stack is ever placed here. _heap_start/_heap_end
 *     bound the whole region; fw/sdk/picorv_soc/syscalls.c's _sbrk()
 *     bump-allocates between them for newlib-nano's malloc().
 *
 *   SHARED 0x60000000 .. 0x60001FFF: the 8 KB mailbox RAM, the one memory
 *     both cores see (rtl/soc/soc.v MBOX_BASE; every other address means each
 *     core's OWN BRAM). Two sections live there, the shared counterparts of
 *     .data and .bss:
 *       .shared      initialised variables (__SHARED, core_picorv32.h): VMA in
 *                    the mailbox RAM, LMA in flash (AT > FLASH, right behind
 *                    .data's image); core 0's Reset_Handler copies it
 *       .shared_bss  NOLOAD, zeroed by core 0's Reset_Handler (__SHARED_BSS)
 *     Both exist on purpose: an initialiser in a NOLOAD-only section would be
 *     silently discarded by the linker, while a variable that needs no
 *     initial value in .shared would cost its bytes in flash. ONLY core 0
 *     initialises them, before main() and so before core 1 can run; core 1's
 *     start-up (core1_entry in startup.S) never touches them, or
 *     each restart of core 1 would reset the shared state under core 0's
 *     feet. Both are empty in a program that uses neither, and the loops
 *     then do nothing.
 *
 *   Both sizes are core0's tile parameters in rtl/soc/soc.v (CORE0_BRAM_BITS,
 *     CORE0_HEAP_BITS, and the STACKADDR derived from the first) and must
 *     be kept in sync with them by hand; the ASSERTs at the end catch a
 *     LENGTH edited here alone, not an RTL edit. The sizes have changed
 *     twice. The single core had a 64 KB BRAM and a 64 KB heap. With two CPU
 *     tiles on the device's 50 RAMB36 the heap was cut to 16 KB, the memory
 *     nothing used, and the BRAM stayed 64 KB. Then both were set to 32 KB:
 *     measured use is at most ~10.5 KB of BRAM and ~1.2 KB of heap, so the
 *     BRAM halves and the heap doubles (the heap stays its own region so a
 *     runaway allocator faults there, never in .data/.bss/stack); the freed
 *     blocks are headroom (see rtl/soc/soc.v's "CPU tiles" for the budget).
 *     core1's tile has the same sizes, so this one script describes both.
 *

 * KEEP() is load-bearing for .isr_vector/.itcm/.boot: the firmware links
 * with -ffunction-sections/--gc-sections and the CPU reaches the reset
 * handler and IRQ stub by address, not by symbol, so without KEEP the
 * collector would drop them and the first IRQ (or reset!) would jump into
 * garbage.
 *
 * The FLASH origin below is a CPU address. rtl/soc/soc.v biases the flash window
 * by +2MB (its FLASH_PHYS_BASE parameter), so CPU 0x08000000 reads physical
 * flash offset 0x00200000, above the FPGA bitstream. This FLASH origin must
 * be kept in sync by hand against rtl/soc/tile.v's FLASH_BASE localparam and the
 * rest of the +2MB bias's copies -- there is no mechanical check for it any
 * more.
 */

OUTPUT_ARCH("riscv")
ENTRY(Reset_Handler)

MEMORY
{
  BRAM  (rw) : ORIGIN = 0x20000000, LENGTH = 32K
  HEAP  (rw) : ORIGIN = 0x30000000, LENGTH = 32K
  SHARED (rw) : ORIGIN = 0x60000000, LENGTH = 8K
  FLASH (rx) : ORIGIN = 0x08000000, LENGTH = 2M
}

_stack_top = ORIGIN(BRAM) + LENGTH(BRAM);

/* The entire HEAP region, untouched by any SECTIONS output -- newlib-nano's
 * _sbrk() (fw/sdk/picorv_soc/syscalls.c) bump-allocates raw space
 * between these two symbols. No output section is defined for HEAP: there
 * is nothing to place there at link time, only runtime allocations. */
_heap_start = ORIGIN(HEAP);
_heap_end   = ORIGIN(HEAP) + LENGTH(HEAP);

SECTIONS
{
  /* Interrupt vector table: exactly 32 words at the BRAM base, shadowed
   * into flash at _ivt_load_start. */
  .isr_vector 0x20000000 : ALIGN(4)
  {
    _sivt = .;
    KEEP(*(.isr_vector))
    . = ALIGN(4);
    _eivt = .;
  } > BRAM AT > FLASH

  /* IRQ entry stub + __RAMFUNC code, entered at PROGADDR_IRQ. Sits right
   * after the table in BOTH BRAM and flash so one Reset_Handler loop copies
   * the whole header. .itcm.entry goes first so the stub lands on
   * PROGADDR_IRQ regardless of which objects contribute __RAMFUNC code or
   * in what order they are linked; .itcm.* picks up -ffunction-sections
   * subsections. */
  .itcm : ALIGN(4)
  {
    KEEP(*(.itcm.entry))
    KEEP(*(.itcm .itcm.*))
    . = ALIGN(4);
    _eitcm = .;
  } > BRAM AT > FLASH

  _ivt_load_start = LOADADDR(.isr_vector);

  /* Reset handler: runs from flash, so VMA == LMA, pinned at
   * APP_ENTRY_ADDR. */
  .boot 0x08001000 : ALIGN(4)
  {
    KEEP(*(.boot))
    KEEP(*(.boot.*))
    . = ALIGN(4);
  } > FLASH

  /* Executes in place: VMA == LMA, no copy, no AT>. */
  .text : ALIGN(4)
  {
    *(.text.init)
    *(.text .text.*)
    . = ALIGN(4);
  } > FLASH

  /* Also XIP -- kept as its own section for clarity, still flash-resident. */
  .rodata : ALIGN(4)
  {
    *(.rodata .rodata.*)
    *(.srodata .srodata.*)
    . = ALIGN(4);
  } > FLASH

  /* Pinned above the 4K header so all of 0x20000000 .. 0x20000FFF stays
   * reserved for .isr_vector + .itcm even when .itcm is small. */
  .data 0x20001000 : ALIGN(4)
  {
    _sdata = .;
    __global_pointer$ = . + 0x800;
    *(.data .data.*)
    *(.sdata .sdata.*)
    . = ALIGN(4);
    _edata = .;
  } > BRAM AT > FLASH

  _data_load_start = LOADADDR(.data);

  .bss (NOLOAD) : ALIGN(4)
  {
    _sbss = .;
    *(.bss .bss.*)
    *(.sbss .sbss.*)
    *(COMMON)
    . = ALIGN(4);
    _ebss = .;
    /* 1 KB IRQ stack, beyond _ebss so Reset_Handler's zero loop skips it. */
    . = ALIGN(16);
    _irq_stack_bottom = .;
    . += 0x400;
    _irq_stack_top = .;
  } > BRAM

  _end = .;

  /* The mailbox RAM's two sections (see the header). .shared is initialised
   * from flash like .data, with its image placed right behind .data's in the
   * flash region; ALIGN(4) so core 0's word-copy loop is exact. */
  .shared 0x60000000 : ALIGN(4)
  {
    _sshared = .;
    *(.shared .shared.*)
    . = ALIGN(4);
    _eshared = .;
  } > SHARED AT > FLASH

  _shared_load_start = LOADADDR(.shared);

  .shared_bss (NOLOAD) : ALIGN(4)
  {
    _sshared_bss = .;
    *(.shared_bss .shared_bss.*)
    . = ALIGN(4);
    _eshared_bss = .;
  } > SHARED

  /DISCARD/ : { *(.comment) *(.note) *(.note.*) *(.eh_frame) *(.eh_frame_hdr) }
}

/* Build-time guards: catch overflow before it becomes a silent hardware hang.
 * .text/.rodata overflowing FLASH is already caught by ld's native
 * region-overflow check now that VMA == LMA == FLASH for both. */
ASSERT(_edata <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .data overflows BRAM")
ASSERT(_ebss  <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .bss overflows BRAM")
ASSERT((_edata - _sdata) % 4 == 0, "ERROR: .data is not word-sized")

/* Interrupt hard guards: the layout must match rtl/soc/tile.v exactly. */
ASSERT(_sivt == 0x20000000,           "ERROR: vector table must start at the BRAM base")
ASSERT(_eivt - _sivt == 128,          "ERROR: vector table must be exactly 32 words")
ASSERT(ADDR(.itcm) == 0x20000080,     "ERROR: .itcm VMA != PROGADDR_IRQ in rtl/soc/tile.v")
ASSERT(_irq_stub == 0x20000080,       "ERROR: _irq_stub is not first in .itcm (PROGADDR_IRQ)")
ASSERT(LOADADDR(.boot) == 0x08001000, "ERROR: .boot LMA != APP_ENTRY_ADDR in picorv_soc.h")
ASSERT(_eitcm - _sivt <= 0x1000,      "ERROR: .isr_vector + .itcm overflow the 4K header")
ASSERT(LOADADDR(.itcm) == _ivt_load_start + 128, "ERROR: table+.itcm not contiguous in flash -- Reset_Handler copies both with one loop")
ASSERT(_irq_stack_top <= _stack_top,  "ERROR: .bss + IRQ stack collide with the main stack")

/* BRAM/heap hard guards: the layout must match rtl/soc/tile.v's BRAM_BASE/HEAP_BASE
 * and rtl/soc/soc.v's CORE0_BRAM_BITS/CORE0_HEAP_BITS exactly. */
ASSERT(_stack_top == 0x20008000,      "ERROR: _stack_top != STACKADDR (top of BRAM, CORE0_BRAM_BITS in rtl/soc/soc.v)")
ASSERT(_heap_start == 0x30000000,     "ERROR: _heap_start != HEAP_BASE in rtl/soc/tile.v")
ASSERT(_heap_end - _heap_start == 32K, "ERROR: heap size != CORE0_HEAP_BITS in rtl/soc/soc.v")

/* Mailbox RAM guards: the layout must match rtl/soc/soc.v's MBOX_BASE/MBOX_BITS.
 * The two sections start at the region's base and must fit the LOWER half of
 * it together; the UPPER half (0x60001000 up) is the IPC header's fixed
 * SDK region (message pool, log ring -- IPC_SDK_MBOX in fw/sdk/hal/ipc/ipc.h),
 * which the linker does not place and so cannot otherwise see. The native
 * region-overflow check would also catch an overflow of the whole region,
 * but .shared_bss is NOLOAD and these give the failure a clear message. */
ASSERT(_sshared == 0x60000000,        "ERROR: .shared must start at the mailbox RAM base (MBOX_BASE in rtl/soc/soc.v)")
ASSERT(_eshared_bss <= 0x60001000,    "ERROR: .shared + .shared_bss overflow the mailbox RAM's lower half (the upper half is the IPC SDK region, ipc.h)")
ASSERT(LENGTH(SHARED) == 8K,          "ERROR: mailbox RAM size != MBOX_BITS in rtl/soc/soc.v")
ASSERT((_eshared - _sshared) % 4 == 0, "ERROR: .shared is not word-sized")
ASSERT(_sshared_bss == _eshared,      "ERROR: .shared_bss must follow .shared directly")
