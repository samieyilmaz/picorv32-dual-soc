/* PicoRV32 QSPI execute-in-place, Digilent Basys 3
 *
 * .boot, .text and .rodata all run in place from the flash window (VMA ==
 * LMA) through the read-only cache -- flash is never copied for code. Only
 * .data is copied down into BRAM (VMA in BRAM, LMA in flash via AT>), and
 * .bss is zeroed there.
 *
 * The FLASH origin below is a CPU address. rtl/soc.v biases the flash window
 * by +2MB, so CPU 0x00400000 reads physical flash offset 0x00200000 -- which
 * is where scripts/mcs.tcl places the payload, above the FPGA bitstream.
 */

OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  BRAM  (rw) : ORIGIN = 0x00000000, LENGTH = 64K
  FLASH (rx) : ORIGIN = 0x00400000, LENGTH = 2M
}

_stack_top = ORIGIN(BRAM) + LENGTH(BRAM);

SECTIONS
{
  /* Reset handler: runs from flash, so VMA == LMA. */
  .boot : ALIGN(4)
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

  .data : ALIGN(4)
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
