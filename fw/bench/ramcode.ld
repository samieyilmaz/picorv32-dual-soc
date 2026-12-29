  /* build.sh puts this in front of .data in the linker script:
   * the measured code runs in the second block RAM, copied there by bench_init(). */
  .ramcode : ALIGN(4) { _sramcode = .; *(.ramcode*) . = ALIGN(4); _eramcode = .; } > HEAP AT > FLASH
  _lramcode = LOADADDR(.ramcode);
