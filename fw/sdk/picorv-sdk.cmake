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
function(picorv_image name elf_path elf_tgt hex_mode)
  set(out "${CMAKE_BINARY_DIR}")

  add_custom_command(OUTPUT "${out}/${name}.bin"
      COMMAND ${CMAKE_OBJCOPY} -O binary "${elf_path}" "${out}/${name}.bin"
      DEPENDS ${elf_tgt} VERBATIM)

  add_custom_command(OUTPUT "${out}/${name}.dis"
      COMMAND bash -c "${CMAKE_OBJDUMP} -d -S '${elf_path}' > '${out}/${name}.dis'"
      DEPENDS ${elf_tgt} VERBATIM)

  if(hex_mode STREQUAL "words")
    add_custom_command(OUTPUT "${out}/${name}.hex"
        COMMAND python3 "${PICORV_SDK_DIR}/bin2hex.py" --words "${out}/${name}.bin" "${out}/${name}.hex"
        DEPENDS "${out}/${name}.bin" VERBATIM)
  else()
    add_custom_command(OUTPUT "${out}/${name}.hex"
        COMMAND python3 "${PICORV_SDK_DIR}/bin2hex.py" "${out}/${name}.bin" "${out}/${name}.hex" "${FLASH_OFFSET}"
        DEPENDS "${out}/${name}.bin" VERBATIM)
  endif()

  add_custom_target(${name}_image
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
function(picorv_executable target)
  cmake_parse_arguments(PA "" "LDSCRIPT;OUTPUT_NAME" "SOURCES;LIBS;DEFS" ${ARGN})
  if(NOT PA_LDSCRIPT)
    set(PA_LDSCRIPT "${PICORV_SDK_DIR}/picorv_soc/linker/picorv_soc.ld")
  endif()
  add_executable(${target} ${PA_SOURCES})
  target_link_libraries(${target} PRIVATE ${PA_LIBS})
  if(PA_DEFS)
    target_compile_definitions(${target} PRIVATE ${PA_DEFS})
  endif()
  target_link_options(${target} PRIVATE
      "-Wl,-T,${PA_LDSCRIPT}" "-Wl,-Map,${CMAKE_BINARY_DIR}/${PA_OUTPUT_NAME}.map")
  set_target_properties(${target} PROPERTIES
      OUTPUT_NAME ${PA_OUTPUT_NAME} SUFFIX ".elf"
      RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
endfunction()
