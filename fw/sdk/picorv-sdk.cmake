# The reusable half of this firmware's CMake: the recipe for building a
# program against this platform and turning it into flashable images.
# Self-contained -- unlike fw/CMakeLists.txt, this file has no dependency on
# this repo's own tunables (APP, FLASH_OFFSET, ...). It lives right next to
# the rest of what an external project needs -- CMakeLists.txt (picorv-sdk)
# and picorv-sdk-toolchain.cmake are in this same directory -- so that
# directory is the one thing to depend on:
#
#   project(their_program LANGUAGES C ASM)  # -DCMAKE_TOOLCHAIN_FILE=<picorv>/fw/sdk/picorv-sdk-toolchain.cmake
#   add_subdirectory(<picorv>/fw/sdk picorv_sdk)
#   include(<picorv>/fw/sdk/picorv-sdk.cmake)
#
#   picorv_executable(their_program SOURCES main.c LIBS picorv-sdk OUTPUT_NAME their_program)
#   picorv_image(their_program "$<TARGET_FILE:their_program>" their_program byte)
#
# fw/boot/ and fw/examples/ are consumers of this module exactly the same
# way: each include()s it themselves rather than relying on it being
# defined by a parent directory scope, since sibling directories don't
# share a parent's include()s and an external consumer has no parent
# scope to inherit from at all.
#
# DIRECTORY, not GLOBAL: this file sets a plain variable (PICORV_SDK_DIR)
# as well as defining functions. Functions are visible globally regardless
# of which directory processed the include(), but a plain set() variable
# is scoped to whichever directory actually ran it -- a GLOBAL guard would
# let the first consumer's include() (say examples/) win and silently
# no-op every later one (boot/'s), leaving PICORV_SDK_DIR unset there.
include_guard(DIRECTORY)

# picorv_image()'s "byte" mode needs the flash physical offset -- a fixed
# property of this SoC's memory map (rtl/soc.v's FLASH_PHYS_BASE), not
# something each consumer should have to restate, so it defaults here the
# same way LDSCRIPT does below. Our own fw/CMakeLists.txt already defines
# this as a CACHE variable before any subdirectory runs, so this default
# is a no-op for our own build and only matters to an external consumer.
if(NOT DEFINED FLASH_OFFSET)
  set(FLASH_OFFSET "0x200000")
endif()

# This file's own directory (fw/sdk/), captured once here rather than
# referenced as CMAKE_CURRENT_LIST_DIR inside the functions below: CMAKE_
# CURRENT_LIST_DIR inside a function() body is the *caller's* list file, not
# the file the function was defined in (confirmed empirically -- it is easy
# to assume otherwise). CMAKE_SOURCE_DIR would have the same problem, plus
# it resolves to the *including* project's root when consumed externally,
# not this repo's.
set(PICORV_SDK_DIR "${CMAKE_CURRENT_LIST_DIR}")

# ---- a platform image: objcopy/dis/disassembled, hex both modes -----------
#
# name     = output base (the image is produced as ${name}.bin/.hex/.dis)
# elf_path = absolute path (or generator expression) to the .elf
# elf_tgt  = target that produces elf_path (dependency ordering)
# hex_mode = "words" (boot-ROM $readmemh, padded) or "byte" (spiflash.v
#            @-offset image at a flash physical offset)
# Aggregates into ${name}_image so the outputs are never treated as
# intermediates by the Makefile generator. Lands every output in
# CMAKE_BINARY_DIR -- the current build's top build dir, regardless of
# which directory scope calls this function.
# elf_path is listed as a file dependency next to the elf_tgt target on
# purpose: a target-level DEPENDS only orders the build, it carries no
# timestamp. That is harmless when elf_tgt is a real executable target
# (the Makefile generator already turns DEPENDS-on-target into a dependency
# on its output file there), but callers like fw/examples/CMakeLists.txt
# pass a copy_custom_target (firmware_elf) whose elf_path is a plain path
# -- without the file dependency, a rebuild that only changed the elf left
# a stale ${name}.bin behind, and "make isp APP=x" then uploaded the
# previously-selected app. $<TARGET_FILE:...> expressions are fine as file
# dependencies too, so genex callers keep working.
function(picorv_image name elf_path elf_tgt hex_mode)
  set(out "${CMAKE_BINARY_DIR}")

  add_custom_command(OUTPUT "${out}/${name}.bin"
      COMMAND ${CMAKE_OBJCOPY} -O binary "${elf_path}" "${out}/${name}.bin"
      DEPENDS "${elf_path}" ${elf_tgt} VERBATIM)

  add_custom_command(OUTPUT "${out}/${name}.dis"
      COMMAND bash -c "${CMAKE_OBJDUMP} -d -S '${elf_path}' > '${out}/${name}.dis'"
      DEPENDS "${elf_path}" ${elf_tgt} VERBATIM)

  if(hex_mode STREQUAL "words")
    add_custom_command(OUTPUT "${out}/${name}.hex"
        COMMAND python3 "${PICORV_SDK_DIR}/bin2hex.py" --words "${out}/${name}.bin" "${out}/${name}.hex"
        DEPENDS "${out}/${name}.bin" VERBATIM)
  else()
    add_custom_command(OUTPUT "${out}/${name}.hex"
        COMMAND python3 "${PICORV_SDK_DIR}/bin2hex.py" "${out}/${name}.bin" "${out}/${name}.hex" "${FLASH_OFFSET}"
        DEPENDS "${out}/${name}.bin" VERBATIM)
  endif()

  # ALL: a plain `cmake --build .` (no explicit target) builds every image,
  # not just the .elf -- matters most for a standalone example/boot build,
  # where there is no outer "firmware"/"sim" aggregate target to ask for by
  # name instead.
  add_custom_target(${name}_image ALL
      DEPENDS "${out}/${name}.bin" "${out}/${name}.hex" "${out}/${name}.dis")
endfunction()

# ---- a firmware executable: the recipe shared by every program ------------
#
# Links LIBS, places it with LDSCRIPT (defaults to the normal app-layout
# script -- only a program with an unusual memory layout, like fw/boot/'s
# own 8K ROM / 4K RAM bootloader, needs to override it), writes its .map
# alongside, and renames its output to OUTPUT_NAME (the CMake target name
# is often already taken by a same-named convenience custom target, e.g.
# "bootloader"). DEFS are extra target_compile_definitions.
#
# SUFFIX/RUNTIME_OUTPUT_DIRECTORY are set as explicit properties on this
# one target rather than the global CMAKE_EXECUTABLE_SUFFIX/
# CMAKE_RUNTIME_OUTPUT_DIRECTORY variables: fine to force build-wide in our
# own repo, but rude to impose on an external project's unrelated targets.
#
# LIBC (opt-in, default off): links this target against a libc so
# malloc()/free() and printf() work against the HEAP BRAM region
# (rtl/soc.v HEAP_BASE, picorv_soc.ld's _heap_start/_heap_end), plus
# picorv-sdk-libc's _sbrk()/_write() stubs (fw/sdk/picorv_soc/source/
# syscalls.c). Prefers newlib-nano (libc_nano.a/libnosys.a, built
# separately for this project's exact rv32im/ilp32 target -- see
# NEWLIB_NANO_LIBDIR in picorv-sdk-toolchain.cmake, since a vendor
# toolchain's own nano.specs commonly points at archives it doesn't
# actually ship); falls back to the toolchain's bundled full newlib
# (libc.a/libnosys.a, always present alongside the compiler -- see
# TOOLCHAIN_DIR) when NEWLIB_NANO_LIBDIR isn't set up, so LIBC always
# works out of the box, just with a larger binary until nano is built.
# The global CMAKE_EXE_LINKER_FLAGS (-nostdlib) is left untouched for
# every other target -- either libc is added here as explicit extra
# include/lib paths and libraries, not by removing -nostdlib or switching
# to a --specs= file, so the custom crt0 in startup_picorv_soc.S stays the
# entry point (it, not a generic newlib crt0, knows how to shadow-copy
# .isr_vector/.itcm/.data out of flash). Only the full-newlib fallback
# needs --start-group/--end-group (libc.a and libnosys.a refer to each
# other's symbols there); newlib-nano resolved cleanly in one pass when
# both were spiked against the real toolchain -- confirmed empirically,
# not assumed, for both paths.
function(picorv_executable target)
  cmake_parse_arguments(PA "LIBC" "LDSCRIPT;OUTPUT_NAME" "SOURCES;LIBS;DEFS" ${ARGN})
  if(NOT PA_LDSCRIPT)
    set(PA_LDSCRIPT "${PICORV_SDK_DIR}/picorv_soc/linker/picorv_soc.ld")
  endif()
  add_executable(${target} ${PA_SOURCES})
  target_link_libraries(${target} PRIVATE ${PA_LIBS})
  if(PA_LIBC)
    if(NOT TARGET picorv-sdk-libc)
      message(FATAL_ERROR "picorv_executable(${target} ... LIBC) requires picorv-sdk-libc -- add_subdirectory the SDK before calling this")
    endif()
    target_sources(${target} PRIVATE $<TARGET_OBJECTS:picorv-sdk-libc>)
    # target_link_LIBRARIES, not target_link_options: CMake places
    # target_link_options()'s flags before the object files on the final
    # link command (harmless for the global -nostdlib/--gc-sections/-lgcc
    # above, which nothing currently needs symbols from, but fatal for an
    # archive -- ld only pulls an archive member to satisfy a reference it
    # has already seen, so the libc libraries below must come after the
    # objects that call malloc()/printf()/etc, which target_link_libraries
    # achieves).
    if(EXISTS "${NEWLIB_NANO_LIBDIR}/libc_nano.a")
      target_link_libraries(${target} PRIVATE
          "-L${NEWLIB_NANO_LIBDIR}" "-lc_nano" "-lnosys" "-lgcc")
    else()
      # message(WARNING), not FATAL_ERROR: this function runs at CMake
      # CONFIGURE time, for the whole project (fw/examples/CMakeLists.txt
      # unconditionally add_subdirectory(heap)s, which unconditionally
      # calls this with LIBC -- there's no lazy/deferred evaluation to
      # hook into here). A FATAL_ERROR here would block configuring the
      # entire project -- blink/seg7/switches/muldiv/the bootloader
      # included -- over a toolchain only ${target} needs; this fallback
      # keeps the build working regardless, just bigger.
      message(WARNING "picorv_executable(${target} ... LIBC): newlib-nano not found (${NEWLIB_NANO_LIBDIR}/libc_nano.a) -- falling back to the toolchain's full newlib for ${target} (larger binary). See NEWLIB_NANO_LIBDIR's comment in picorv-sdk-toolchain.cmake to build newlib-nano for rv32im/ilp32.")
      target_link_libraries(${target} PRIVATE
          "-Wl,--start-group" "-lc" "-lnosys" "-lgcc" "-Wl,--end-group")
    endif()
  endif()
  if(PA_DEFS)
    target_compile_definitions(${target} PRIVATE ${PA_DEFS})
  endif()
  target_link_options(${target} PRIVATE
      "-Wl,-T,${PA_LDSCRIPT}" "-Wl,-Map,${CMAKE_BINARY_DIR}/${PA_OUTPUT_NAME}.map")
  set_target_properties(${target} PROPERTIES
      OUTPUT_NAME ${PA_OUTPUT_NAME} SUFFIX ".elf"
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
endfunction()
