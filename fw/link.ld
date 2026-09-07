/* PicoRV32 QSPI boot-to-BRAM, Digilent Basys 3
 *
 * .boot executes in place from the flash window (VMA == LMA) and copies the
 * application down into BRAM; everything else is linked for BRAM (VMA) but
 * stored in flash (LMA) via AT>.
 *
 * The FLASH origin below is a CPU address. rtl/soc.v biases the flash window
 * by +2MB, so CPU 0x00400000 reads physical flash offset 0x00200000 -- which
 * is where scripts/mcs.tcl places the payload, above the FPGA bitstream.
 */

OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  BRAM  (rwx) : ORIGIN = 0x00000000, LENGTH = 32K
  FLASH (rx)  : ORIGIN = 0x00400000, LENGTH = 2M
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

  /* Copied blob: _stext .. _edata in BRAM, loaded from _app_load_start. */
  .text : ALIGN(4)
  {
    _stext = .;
    *(.text.init)
    *(.text .text.*)
    *(.rodata .rodata.*)
    *(.srodata .srodata.*)
    . = ALIGN(4);
  } > BRAM AT > FLASH

  .data : ALIGN(4)
  {
    __global_pointer$ = . + 0x800;
    *(.data .data.*)
    *(.sdata .sdata.*)
    . = ALIGN(4);
    _edata = .;
  } > BRAM AT > FLASH

  _app_load_start = LOADADDR(.text);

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

/* Build-time guards: catch overflow before it becomes a silent hardware hang. */
ASSERT(_edata <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .text/.data overflow BRAM")
ASSERT(_ebss  <= ORIGIN(BRAM) + LENGTH(BRAM), "ERROR: .bss overflows BRAM")
ASSERT((_edata - _stext) % 4 == 0, "ERROR: copied region is not word-sized")
