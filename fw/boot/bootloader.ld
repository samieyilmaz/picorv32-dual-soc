/* UART in-system-programmer bootloader, baked into the bitstream as an
 * initialised boot ROM (rtl/bootrom.v, BOOTROM_INIT <- this build's
 * bootloader.hex). See fw/device/picorv_soc/linker/picorv_soc.ld for the
 * app's linker script; this one is deliberately much simpler -- no IRQ
 * vector table (the bootloader never unmasks IRQs), no flash window (all
 * flash access is bitbanged through SPIMEM->CFG, never the memory-mapped
 * window), and everything fits in two small, fixed regions:
 *
 *   ROM 0x1FFF0000 .. 0x1FFF1FFF (8 KB): .text/.rodata, execute in place,
 *     read-only -- rtl/soc.v drops writes to this window (acked, never
 *     applied). PROGADDR_RESET = 0x1FFF0000 == _start (see bootrom_sel in
 *     rtl/soc.v).
 *
 *   RAM 0x2000F000 .. 0x2000FFFF (4 KB): .data (copied from ROM by
 *     startup_boot.S)/.bss/stack, borrowed from the TOP of the 64 KB app
 *     BRAM -- the app reinitialises the whole of BRAM itself once it
 *     starts, so nothing here needs to survive the jump to it.
 */

OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  ROM (rx) : ORIGIN = 0x1FFF0000, LENGTH = 8K
  RAM (rw) : ORIGIN = 0x2000F000, LENGTH = 4K
}

_stack_top = ORIGIN(RAM) + LENGTH(RAM);   /* 0x20010000, == STACKADDR in rtl/soc.v */

SECTIONS
{
  .text : ALIGN(4)
  {
    *(.text.startup_boot)   /* _start first, so it lands exactly on PROGADDR_RESET */
    *(.text .text.*)
    . = ALIGN(4);
  } > ROM

  .rodata : ALIGN(4)
  {
    *(.rodata .rodata.*)
    *(.srodata .srodata.*)
    . = ALIGN(4);
  } > ROM

  .data : ALIGN(4)
  {
    _sdata = .;
    __global_pointer$ = . + 0x800;
    *(.data .data.*)
    *(.sdata .sdata.*)
    . = ALIGN(4);
    _edata = .;
  } > RAM AT > ROM

  _data_load_start = LOADADDR(.data);
  _erom = LOADADDR(.data) + SIZEOF(.data);   /* end of all ROM-resident content */

  .bss (NOLOAD) : ALIGN(4)
  {
    _sbss = .;
    *(.bss .bss.*)
    *(.sbss .sbss.*)
    *(COMMON)
    . = ALIGN(4);
    _ebss = .;
  } > RAM

  _end = .;

  /DISCARD/ : { *(.comment) *(.note) *(.note.*) *(.eh_frame) *(.eh_frame_hdr) }
}

/* Build-time guards, mirroring picorv_soc.ld's style. .text/.rodata/.data
 * overflowing ROM would already fail as a native "region overflowed"
 * error; _erom's explicit check just gives that failure a clearer message. */
ASSERT(_start == 0x1FFF0000,                  "ERROR: bootloader entry != PROGADDR_RESET (rtl/soc.v)")
ASSERT(_erom <= ORIGIN(ROM) + LENGTH(ROM),     "ERROR: bootloader image overflows the 8K boot ROM")
ASSERT(_ebss <= ORIGIN(RAM) + LENGTH(RAM),     "ERROR: bootloader .bss overflows its 4K RAM")
ASSERT((_edata - _sdata) % 4 == 0,             "ERROR: bootloader .data is not word-sized")

/* 1 KB of headroom between .bss and the stack -- not something the native
 * region-overflow check can see, since it only knows about linked
 * sections, not the runtime stack that grows down from _stack_top. */
ASSERT(_stack_top - _ebss >= 0x400,            "ERROR: bootloader stack headroom < 1K")
