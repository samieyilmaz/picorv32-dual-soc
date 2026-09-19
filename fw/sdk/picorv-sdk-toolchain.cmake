# RISC-V bare-metal toolchain for the PicoRV32 SoC firmware. Lives next to
# picorv-sdk.cmake and the rest of the platform in this directory, so both
# this file and CMakeLists.txt/picorv-sdk.cmake are the one thing an
# external project needs to depend on -- see picorv-sdk.cmake's header
# comment for the full recipe.
#
#   cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/picorv-sdk-toolchain.cmake
#
# The compiler must be told explicitly what it is: no OS, no libc, bare RV32IM.
# CMAKE_SYSTEM_NAME Generic keeps CMake from probing for a host libc or a cross
# sysroot that does not exist, and CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY
# stops the configure-time project() sanity check from trying to link an
# executable against libc.
#
# TOOLCHAIN_DIR: no machine-specific path is hardcoded here -- picked, in
# order, from env PICORV_TOOLCHAIN, -DTOOLCHAIN_DIR=..., or whichever of
# riscv64-unknown-elf-gcc / riscv32-unknown-elf-gcc is first on PATH
# (checked in that order). The riscv32- name matches a from-source
# riscv-gnu-toolchain build configured --with-arch=rv32im --with-abi=ilp32
# --enable-languages=c,c++ (see NEWLIB_NANO_LIBDIR's comment below for the
# configure recipe) -- a single-target build with its own matching
# libstdc++/libsupc++ for this exact target, unlike the vendor toolchain's
# riscv64- binaries. Nothing found in any of these is a hard error: every
# target needs a working compiler, so there is no useful partial build to
# fall back to.
if(NOT DEFINED TOOLCHAIN_DIR)
  if(DEFINED ENV{PICORV_TOOLCHAIN})
    set(TOOLCHAIN_DIR "$ENV{PICORV_TOOLCHAIN}" CACHE PATH
        "bin dir containing <prefix>gcc etc. -- see TOOLCHAIN_PREFIX")
  else()
    find_program(PICORV_DEFAULT_GCC_RV64 riscv64-unknown-elf-gcc)
    find_program(PICORV_DEFAULT_GCC_RV32 riscv32-unknown-elf-gcc)
    if(PICORV_DEFAULT_GCC_RV64)
      set(PICORV_DEFAULT_GCC "${PICORV_DEFAULT_GCC_RV64}")
    elseif(PICORV_DEFAULT_GCC_RV32)
      set(PICORV_DEFAULT_GCC "${PICORV_DEFAULT_GCC_RV32}")
    else()
      message(FATAL_ERROR
          "No RISC-V toolchain found. Set the PICORV_TOOLCHAIN environment "
          "variable or pass -DTOOLCHAIN_DIR=<bin dir>, or put a "
          "riscv64-unknown-elf-gcc or riscv32-unknown-elf-gcc on PATH.")
    endif()
    get_filename_component(PICORV_DEFAULT_TOOLCHAIN_DIR "${PICORV_DEFAULT_GCC}" DIRECTORY)
    set(TOOLCHAIN_DIR "${PICORV_DEFAULT_TOOLCHAIN_DIR}" CACHE PATH
        "bin dir containing <prefix>gcc etc. -- see TOOLCHAIN_PREFIX")
  endif()
endif()

# TOOLCHAIN_PREFIX: the binary naming convention inside TOOLCHAIN_DIR (e.g.
# "riscv64-unknown-elf-" so CMAKE_C_COMPILER becomes
# "<TOOLCHAIN_DIR>/riscv64-unknown-elf-gcc"). Auto-detected by checking
# which of the two known prefixes' gcc actually exists IN TOOLCHAIN_DIR --
# not by how TOOLCHAIN_DIR itself was found, so setting only
# PICORV_TOOLCHAIN (or -DTOOLCHAIN_DIR=...) is enough regardless of which
# naming convention that directory uses; no separate prefix flag needed for
# the two prefixes this file knows about. Override with
# -DTOOLCHAIN_PREFIX=... (or env PICORV_TOOLCHAIN_PREFIX) only for some
# other prefix entirely.
if(NOT DEFINED TOOLCHAIN_PREFIX)
  if(DEFINED ENV{PICORV_TOOLCHAIN_PREFIX})
    set(TOOLCHAIN_PREFIX "$ENV{PICORV_TOOLCHAIN_PREFIX}" CACHE STRING
        "toolchain binary prefix, e.g. riscv64-unknown-elf-")
  elseif(EXISTS "${TOOLCHAIN_DIR}/riscv64-unknown-elf-gcc")
    set(TOOLCHAIN_PREFIX "riscv64-unknown-elf-" CACHE STRING
        "toolchain binary prefix, e.g. riscv64-unknown-elf-")
  elseif(EXISTS "${TOOLCHAIN_DIR}/riscv32-unknown-elf-gcc")
    set(TOOLCHAIN_PREFIX "riscv32-unknown-elf-" CACHE STRING
        "toolchain binary prefix, e.g. riscv64-unknown-elf-")
  else()
    message(FATAL_ERROR
        "TOOLCHAIN_DIR (${TOOLCHAIN_DIR}) has neither riscv64-unknown-elf-gcc "
        "nor riscv32-unknown-elf-gcc -- pass -DTOOLCHAIN_PREFIX=<prefix> "
        "for a differently-named toolchain.")
  endif()
endif()

# NEWLIB_NANO_LIBDIR: for programs that opt into picorv_executable()'s
# LIBC flag (see picorv-sdk.cmake) -- a separate lib dir, not TOOLCHAIN_DIR,
# because a vendor toolchain (Xilinx's included) commonly ships a
# nano.specs file without the actual libc_nano.a/libnosys.a archives it
# points at (confirmed on this project's own vendor toolchain: linking
# against it fails with "cannot find -lc_nano"). No default is guessed
# here -- unlike a compiler binary, there is no PATH convention for "a lib
# dir with a matching libc_nano.a" to search for. Set it via env
# PICORV_NEWLIB_NANO or -DNEWLIB_NANO_LIBDIR=..., pointing at any
# riscv-gnu-toolchain build's <prefix>/riscv32-unknown-elf/lib for a
# target configured --with-arch=rv32im --with-abi=ilp32 (soft-float,
# matching this project exactly -- the default multilib "elf" release
# tarballs from github.com/riscv-collab/riscv-gnu-toolchain are NOT
# usable here: they're single-target hard-float builds, confirmed via
# "can't link double-float modules with soft-float modules"). Building one
# yourself: clone that repo, then from its root,
#   ./configure --prefix=<anywhere> --with-arch=rv32im --with-abi=ilp32
#   make -j$(nproc)   # newlib is the default libc; this also builds and
#                      # merges in a matching libc_nano.a/libnosys.a
# Left unset by default is not a hard error *here* (unlike TOOLCHAIN_DIR
# above), since only a target that actually passes LIBC needs this one --
# but picorv-sdk.cmake's picorv_executable() does FATAL_ERROR at configure
# time for that target if it's missing when LIBC is requested. There is
# deliberately no fallback to the toolchain's bundled full newlib any
# more: that path was tried and its memcmp() hangs permanently on real
# hardware on a misaligned pointer (see picorv-sdk.cmake's LIBC comment).
if(NOT DEFINED NEWLIB_NANO_LIBDIR)
  if(DEFINED ENV{PICORV_NEWLIB_NANO})
    set(NEWLIB_NANO_LIBDIR "$ENV{PICORV_NEWLIB_NANO}" CACHE PATH
        "lib dir containing libc_nano.a, built for rv32im/ilp32")
  else()
    set(NEWLIB_NANO_LIBDIR "" CACHE PATH
        "lib dir containing libc_nano.a, built for rv32im/ilp32")
  endif()
endif()

set(CMAKE_SYSTEM_NAME Generic)
set(CMAKE_SYSTEM_PROCESSOR riscv32)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

set(CMAKE_C_COMPILER   "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}gcc")
set(CMAKE_ASM_COMPILER "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}gcc")
set(CMAKE_AR           "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}ar")
set(CMAKE_OBJCOPY      "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}objcopy")
set(CMAKE_OBJDUMP      "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}objdump")
set(CMAKE_NM           "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}nm")
set(CMAKE_SIZE         "${TOOLCHAIN_DIR}/${TOOLCHAIN_PREFIX}size")

set(CMAKE_POSITION_INDEPENDENT_CODE OFF)

set(CMAKE_C_FLAGS
    "-march=rv32im -mabi=ilp32 -Os -ffreestanding -fno-builtin -std=c11 \
     -Wall -Wextra -msmall-data-limit=0 -ffunction-sections -fdata-sections"
    CACHE STRING "" FORCE)
set(CMAKE_ASM_FLAGS "-march=rv32im -mabi=ilp32" CACHE STRING "" FORCE)
# --gc-sections pairs with -ffunction-sections/-fdata-sections above and
# applies to every executable in this build (boot, examples, sim images
# alike), so it lives here instead of being repeated in each CMakeLists.txt.
set(CMAKE_EXE_LINKER_FLAGS
    "-nostdlib -Wl,--no-warn-rwx-segments -Wl,--gc-sections -lgcc" CACHE STRING "" FORCE)