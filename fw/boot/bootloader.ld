/* UART in-system-programmer bootloader, baked into the bitstream as an
 * initialised boot ROM (rtl/bootrom.v, BOOTROM_INIT <- this build's
 * bootloader.hex). See fw/sdk/picorv_soc/linker/picorv_soc.ld for the
 * app's linker script; this one is deliberately much simpler -- no IRQ
 * vector table (the bootloader never unmasks IRQs), no flash window (all
 * flash access is bitbanged through SPIMEM->CFG, never the memory-mapped
 * window), and everything fits in two small, fixed regions:
 *
 *   ROM 0x1FFF0000 .. 0x1FFF1EFF (the first 7.75 KB of the 8 KB boot ROM):
 *     .text/.rodata, execute in place, read-only -- rtl/soc.v drops writes to
 *     this window (acked, never applied). PROGADDR_RESET = 0x1FFF0000 ==
 *     _start (core 0's PROGADDR_RESET_L in rtl/soc.v).
 *
 *   STUB 0x1FFF1F00 .. 0x1FFF1FFF (the last 256 bytes of the boot ROM): core
 *     1's start-up stub, its reset vector (PROGADDR_RESET_C1 in rtl/soc.v).
 *     It shares the ROM image but nothing else with the bootloader: no RAM,
 *     no UART, no flash bit-bang -- see startup_boot.S. Core 1 is held in
 *     reset until core 0 starts it, so the bootloader never runs alongside
 *     it, and the stub never runs at all in a single-core system.
 *
 *   RAM 0x20007000 .. 0x20007FFF (4 KB): .data (copied from ROM by
 *     startup_boot.S)/.bss/stack, borrowed from the TOP of the 32 KB app
 *     BRAM -- the app reinitialises the whole of BRAM itself once it
 *     starts, so nothing here needs to survive the jump to it.
 */

OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  ROM  (rx) : ORIGIN = 0x1FFF0000, LENGTH = 0x1F00
  STUB (rx) : ORIGIN = 0x1FFF1F00, LENGTH = 0x100
  RAM (rw) : ORIGIN = 0x20007000, LENGTH = 4K
}

_stack_top = ORIGIN(RAM) + LENGTH(RAM);   /* 0x20008000, == STACKADDR in rtl/soc.v */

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

  /* Core 1's reset vector. KEEP: nothing in the bootloader references it, so
   * --gc-sections would drop it. objcopy pads the gap before it with zeros,
   * so the image is one flat 8 KB with the stub at its end. */
  .core1_stub : ALIGN(4)
  {
    KEEP(*(.core1_stub))
  } > STUB

  /DISCARD/ : { *(.comment) *(.note) *(.note.*) *(.eh_frame) *(.eh_frame_hdr) }
}

/* Build-time guards, mirroring picorv_soc.ld's style. .text/.rodata/.data
 * overflowing ROM would already fail as a native "region overflowed"
 * error; _erom's explicit check just gives that failure a clearer message. */
ASSERT(_start == 0x1FFF0000,                  "ERROR: bootloader entry != PROGADDR_RESET (rtl/soc.v)")
ASSERT(_erom <= ORIGIN(ROM) + LENGTH(ROM),     "ERROR: bootloader image overflows the boot ROM below core 1's stub (7.75K)")
ASSERT(core1_stub == 0x1FFF1F00,               "ERROR: core 1 stub != PROGADDR_RESET_C1 (rtl/soc.v, CORE1_STUB_ADDR in picorv_soc.h)")
ASSERT(SIZEOF(.core1_stub) <= 0x100,           "ERROR: core 1 stub overflows its 256 bytes")
ASSERT(_ebss <= ORIGIN(RAM) + LENGTH(RAM),     "ERROR: bootloader .bss overflows its 4K RAM")
ASSERT((_edata - _sdata) % 4 == 0,             "ERROR: bootloader .data is not word-sized")

/* 1 KB of headroom between .bss and the stack -- not something the native
 * region-overflow check can see, since it only knows about linked
 * sections, not the runtime stack that grows down from _stack_top. */
ASSERT(_stack_top - _ebss >= 0x400,            "ERROR: bootloader stack headroom < 1K")
