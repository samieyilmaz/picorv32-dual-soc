/* The boot ROM image's linker script: the trampoline (fw/boot/
 * trampoline.S) at core 0's reset vector, core 1's stub pinned to the last
 * 256 bytes of the ROM -- the two fixed regions of the 8 KB boot ROM
 * (the first, a few words, is all the ROM holds now that the ISP protocol is
 * hardware).
 * No RAM region at all: neither piece of code has any.
 */

OUTPUT_ARCH("riscv")
ENTRY(_start)

MEMORY
{
  ROM  (rx) : ORIGIN = 0x1FFF0000, LENGTH = 0x1F00
  STUB (rx) : ORIGIN = 0x1FFF1F00, LENGTH = 0x100
}

SECTIONS
{
  .text : ALIGN(4)
  {
    *(.text.trampoline)   /* _start first, exactly on PROGADDR_RESET */
    *(.text .text.*)
    . = ALIGN(4);
  } > ROM

  /* Core 1's reset vector. KEEP: nothing references it, so --gc-sections
   * would drop it. objcopy pads the gap before it with zeros, so the image
   * is one flat 8 KB with the stub at its end. */
  .core1_stub : ALIGN(4)
  {
    KEEP(*(.core1_stub))
  } > STUB

  /DISCARD/ : { *(.comment) *(.note) *(.note.*) *(.eh_frame) *(.eh_frame_hdr) }
}

ASSERT(_start == 0x1FFF0000,                 "ERROR: trampoline entry != PROGADDR_RESET (rtl/soc/soc.v)")
ASSERT(core1_stub == 0x1FFF1F00,             "ERROR: core 1 stub != PROGADDR_RESET_C1 (rtl/soc/soc.v, CORE1_STUB_ADDR in picorv_soc.h)")
ASSERT(SIZEOF(.core1_stub) <= 0x100,         "ERROR: core 1 stub overflows its 256 bytes")
ASSERT(LOADADDR(.text) + SIZEOF(.text) <= ORIGIN(ROM) + LENGTH(ROM),
                                              "ERROR: trampoline overflows the boot ROM below core 1's stub (7.75K)")
