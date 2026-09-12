# RISC-V bare-metal toolchain for the PicoRV32 SoC firmware. Lives next to
# picorv-sdk.cmake and the rest of the platform in this directory, so both
# this file and CMakeLists.txt/picorv-sdk.cmake are the one thing an
# external project needs to depend on -- see picorv-sdk.cmake's header
# comment for the full recipe.
#
#   cmake -S fw -B build/fw -DCMAKE_TOOLCHAIN_FILE=fw/sdk/picorv-sdk-toolchain.cmake
#
# The compiler must be told explicitly what it is: no OS, no libc, plain RV32I.
# CMAKE_SYSTEM_NAME Generic keeps CMake from probing for a host libc or a cross
# sysroot that does not exist, and CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY
# stops the configure-time project() sanity check from trying to link an
# executable against libc.
#
# Point TOOLCHAIN_DIR at another vendor bin dir (env PICORV_TOOLCHAIN or
# -DTOOLCHAIN_DIR=...) if your RISC-V tools are not in Xilinx's tree.

if(NOT DEFINED TOOLCHAIN_DIR)
  set(TOOLCHAIN_DIR "$ENV{HOME}/prog/xilinx/2026.1/gnu/riscv/lin/bin" CACHE PATH
      "bin dir containing riscv64-unknown-elf-*")
endif()

set(CMAKE_SYSTEM_NAME Generic)
set(CMAKE_SYSTEM_PROCESSOR riscv32)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

set(CMAKE_C_COMPILER   "${TOOLCHAIN_DIR}/riscv64-unknown-elf-gcc")
set(CMAKE_ASM_COMPILER "${TOOLCHAIN_DIR}/riscv64-unknown-elf-gcc")
set(CMAKE_AR           "${TOOLCHAIN_DIR}/riscv64-unknown-elf-ar")
set(CMAKE_OBJCOPY      "${TOOLCHAIN_DIR}/riscv64-unknown-elf-objcopy")
set(CMAKE_OBJDUMP      "${TOOLCHAIN_DIR}/riscv64-unknown-elf-objdump")
set(CMAKE_NM           "${TOOLCHAIN_DIR}/riscv64-unknown-elf-nm")
set(CMAKE_SIZE         "${TOOLCHAIN_DIR}/riscv64-unknown-elf-size")

set(CMAKE_POSITION_INDEPENDENT_CODE OFF)

set(CMAKE_C_FLAGS
    "-march=rv32i -mabi=ilp32 -Os -ffreestanding -fno-builtin -std=c11 \
     -Wall -Wextra -msmall-data-limit=0 -ffunction-sections -fdata-sections"
    CACHE STRING "" FORCE)
set(CMAKE_ASM_FLAGS "-march=rv32i -mabi=ilp32" CACHE STRING "" FORCE)
# --gc-sections pairs with -ffunction-sections/-fdata-sections above and
# applies to every executable in this build (boot, examples, sim images
# alike), so it lives here instead of being repeated in each CMakeLists.txt.
set(CMAKE_EXE_LINKER_FLAGS
    "-nostdlib -Wl,--no-warn-rwx-segments -Wl,--gc-sections -lgcc" CACHE STRING "" FORCE)