#!/bin/bash
# build.sh <cpu> <program> <where> <opt> <iterations> <outdir> [extra -D...]
#   cpu      picorv32 | picorv32x2 (both cores)
#   program  coremark | dhrystone
#   where    flash (in place, through the 8 KB cache) | ram (the measured code
#            in the second block RAM)
#   opt      O2, O3, ...
#   iterations  0 lets CoreMark choose, for 10 s or more
# Writes <outdir>/<cpu>-<program>-<where>-<opt>.{elf,bin,hex}.
set -e
cpu=$1 prog=$2 where=$3 opt=$4 iter=$5 out=$6; shift 6
B=$(cd "$(dirname "$0")" && pwd); F=$B/..; S=$F/sdk
name=$cpu-$prog-$where-$opt; W=$out/$name.o; mkdir -p "$W"
cores=1; [ "$cpu" = picorv32x2 ] && cores=2

P=${PICORV_TOOLCHAIN:?set it to the RISC-V toolchain\'s bin directory}
T=$P/riscv32-unknown-elf-; [ -x "${T}gcc" ] || T=$P/riscv64-unknown-elf-
M="-march=rv32im -mabi=ilp32 -msmall-data-limit=0"; L=$S/picorv32/picorv_soc.ld
PLAT="$S/picorv32/startup.S $S/picorv32/irq.c $S/picorv32/system.c $S/hal/ipc/ipc.c $S/hal/delay/delay.c"
HEX=(-O verilog --change-addresses=-0x07E00000)
D="-DBENCH_CORES=$cores -DMULTITHREAD=$cores -DITERATIONS=$iter $*"
CF="$M -$opt -ffreestanding -fbuiltin -I$S -I$B -I$B/coremark -I$B/vendor/coremark -I$B/vendor/dhrystone"
platform() { "${T}gcc" $M -O2 -ffreestanding -ffunction-sections -fdata-sections -fno-tree-loop-distribute-patterns \
             -DBENCH_NAME="\"$name\"" $D -I$S -I$B -c "$1" -o "$W/$(basename "$1").o"; }
measured() { "${T}gcc" $CF $D "${@:2}" -c "$1" -o "$W/$(basename "$1").o"
    if [ "$where" = ram ] && [ "$(basename "$1")" != core_main.c ]; then
        r=(); for s in text text.startup text.unlikely rodata rodata.str1.4 rodata.str1.1 rodata.cst4 rodata.cst8; do
            r+=(--rename-section ".$s=.ramcode.$s"); done
        "${T}objcopy" "${r[@]}" "$W/$(basename "$1").o"; fi; }

for f in $PLAT $S/hal/uart/uart.c $B/bench.c; do platform "$f"; done
measured $B/bench_str.c -fno-tree-loop-distribute-patterns
if [ "$prog" = coremark ]; then
    for f in list_join matrix state util main; do measured $B/vendor/coremark/core_$f.c "-DFLAGS_STR=\"-$opt\""; done
    "${T}gcc" $M -O2 -ffreestanding -ffunction-sections -DBENCH_NAME="\"$name\"" "-DFLAGS_STR=\"-$opt\"" $D \
        -I$S -I$B -I$B/coremark -I$B/vendor/coremark -c $B/coremark/core_portme.c -o "$W/portme.o"
else
    # its rules: two files compiled apart, no procedure merged into another
    for f in dhry_1 dhry_2; do measured $B/vendor/dhrystone/$f.c -std=gnu89 -w -fno-inline -DTIME -Dmain=dhry_main; done
    platform $B/dhrystone/dhry_port.c
fi
[ "$where" = ram ] && { awk -v f="$B/ramcode.ld" '/^ *\.data .*:/ { while ((getline x < f) > 0) print x } { print }' "$L" > "$W/ram.ld"; L=$W/ram.ld; }
"${T}gcc" $M -nostdlib -nostartfiles -Wl,--gc-sections -Wl,--no-warn-rwx-segments -Wl,-T,$L \
    -o "$out/$name.elf" "$W"/*.o -lgcc
"${T}objcopy" -O binary --gap-fill 0xFF "$out/$name.elf" "$out/$name.bin"
"${T}objcopy" "${HEX[@]}" "$out/$name.elf" "$out/$name.hex"
