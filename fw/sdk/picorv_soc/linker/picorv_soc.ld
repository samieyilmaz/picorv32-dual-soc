/* PicoRV32 QSPI execute-in-place, Digilent Basys 3
 *
 * Memory map (addresses must match rtl/soc.v) -- see the header comment
 * in rtl/soc.v for the full table and its rationale.
 *
 *   Nothing at all is decoded below the flash window in rtl/soc.v, so the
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
 *     bootloader.ld) and the bootloader jumps here.
 *
 *   HEAP 0x30000000 .. 0x3000FFFF: a second, independent rtl/bram.v
 *     instance (64 KB), dedicated to the heap and nothing else -- no code,
 *     .data, .bss or stack is ever placed here. _heap_start/_heap_end
 *     bound the whole region; fw/sdk/picorv_soc/source/syscalls.c's _sbrk()
 *     bump-allocates between them for newlib-nano's malloc().
 *

 * KEEP() is load-bearing for .isr_vector/.itcm/.boot: the firmware links
 * with -ffunction-sections/--gc-sections and the CPU reaches the reset
 * handler and IRQ stub by address, not by symbol, so without KEEP the
 * collector would drop them and the first IRQ (or reset!) would jump into
 * garbage.
 *
 * The FLASH origin below is a CPU address. rtl/soc.v biases the flash window
 * by +2MB (its FLASH_PHYS_BASE parameter), so CPU 0x08000000 reads physical
 * flash offset 0x00200000, above the FPGA bitstream. This FLASH origin must
 * be kept in sync by hand against rtl/soc.v's FLASH_BASE localparam and the
 * rest of the +2MB bias's copies -- there is no mechanical check for it any
 * more.
 */

OUTPUT_ARCH("riscv")
ENTRY(Reset_Handler)

MEMORY
{
  BRAM  (rw) : ORIGIN = 0x20000000, LENGTH = 64K
  HEAP  (rw) : ORIGIN = 0x30000000, LENGTH = 64K
  FLASH (rx) : ORIGIN = 0x08000000, LENGTH = 2M
}

_stack_top = ORIGIN(BRAM) + LENGTH(BRAM);

/* The entire HEAP region, untouched by any SECTIONS output -- newlib-nano's
 * _sbrk() (fw/sdk/picorv_soc/source/syscalls.c) bump-allocates raw space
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

  /DISCARD/ : { *(.comment) *(.note) *(.note.*) *(.eh_frame) *(.eh_frame_hdr) }
}

/* Build-time guards: catch overflow before it becomes a silent hardware hang.
 * .text/.rodata overflowing FLASH is already caught by ld's native
 * region-overflow check now that VMA == LMA == FLASH for both. */
ASSERT(_edata <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .data overflows BRAM")
ASSERT(_ebss  <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .bss overflows BRAM")
ASSERT((_edata - _sdata) % 4 == 0, "ERROR: .data is not word-sized")

/* Interrupt hard guards: the layout must match rtl/soc.v exactly. */
ASSERT(_sivt == 0x20000000,           "ERROR: vector table must start at the BRAM base")
ASSERT(_eivt - _sivt == 128,          "ERROR: vector table must be exactly 32 words")
ASSERT(ADDR(.itcm) == 0x20000080,     "ERROR: .itcm VMA != PROGADDR_IRQ in rtl/soc.v")
ASSERT(_irq_stub == 0x20000080,       "ERROR: _irq_stub is not first in .itcm (PROGADDR_IRQ)")
ASSERT(LOADADDR(.boot) == 0x08001000, "ERROR: .boot LMA != APP_ENTRY_ADDR in picorv_soc.h")
ASSERT(_eitcm - _sivt <= 0x1000,      "ERROR: .isr_vector + .itcm overflow the 4K header")
ASSERT(LOADADDR(.itcm) == _ivt_load_start + 128, "ERROR: table+.itcm not contiguous in flash -- Reset_Handler copies both with one loop")
ASSERT(_irq_stack_top <= _stack_top,  "ERROR: .bss + IRQ stack collide with the main stack")

/* Heap hard guard: the layout must match rtl/soc.v's HEAP_BASE/HEAP_BITS exactly. */
ASSERT(_heap_start == 0x30000000,     "ERROR: _heap_start != HEAP_BASE in rtl/soc.v")
ASSERT(_heap_end - _heap_start == 64K, "ERROR: heap size != HEAP_BITS in rtl/soc.v")
