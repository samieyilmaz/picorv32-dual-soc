#!/usr/bin/env bash
# Firmware build-sanity checks, ported from the old fw/Makefile into a script
# the CMake `check` target drives:
#
#   check.sh irq   <objdir> <nm>          -- hard vector-address sync: the one
#                                            silent failure mode in this design
#                                            is firmware moving while the
#                                            bitstream keeps jumping to the old
#                                            address. Checks three links:
#                                              rtl/soc.v PROGADDR_IRQ   == firmware.elf's   _irq_stub
#                                              rtl/soc.v PROGADDR_RESET == bootloader.elf's _start
#                                              picorv_soc.h APP_ENTRY_ADDR == firmware.elf's  Reset_Handler
#   check.sh flash <objdir>               -- +2MB flash-bias sync: the same
#                                            physical offset restated in the
#                                            top Makefile, this CMakeLists.txt
#                                            (FLASH_OFFSET), rtl/soc.v
#                                            (FLASH_PHYS_BASE), scripts/mcs.tcl
#                                            and the app linker script's FLASH
#                                            origin -- with only this check --
#                                            not prose -- keeping them together.
#   check.sh map   <objdir> <cc> <inc> <cflags> -- peripheral map sync: every base in
#                                            picorv_soc.h is a hand-copy of a
#                                            localparam in rtl/soc.v. The RTL is
#                                            the authority, so this greps each
#                                            base out of it and emits a
#                                            _Static_assert against the header.
#
# Everything runs with fw/ as the working directory (the CMake custom targets
# set WORKING_DIRECTORY), so the ../rtl/soc.v, ../scripts/mcs.tcl, ../Makefile
# and sdk/... paths below are repo-relative exactly as they were in the
# Makefile.

set -u

check_irq() {
    obj=$1 nm=$2
    fw_irq=$($nm "$obj/firmware.elf"   | awk '/ _irq_stub$/     {print "0x"$1}')
    fw_rst=$($nm "$obj/firmware.elf"   | awk '/ Reset_Handler$/ {print "0x"$1}')
    boot_rst=$($nm "$obj/bootloader.elf" | awk '/ _start$/      {print "0x"$1}')
    rtl_irq=$(grep -oP 'localparam \[31:0\] PROGADDR_IRQ_L\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _)
    rtl_rst=$(grep -oP 'localparam \[31:0\] PROGADDR_RESET_L\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _)
    hdr_flash=$(grep -oP '#define FLASH_BASE\s+\K0x[0-9a-fA-F]+' sdk/picorv_soc/include/picorv_soc.h)
    app_entry_off=$(grep -oP '#define APP_ENTRY_ADDR\s+\(FLASH_BASE \+ \K0x[0-9a-fA-F]+' sdk/picorv_soc/include/picorv_soc.h)
    test -n "$hdr_flash"    || { echo "check-irq: FLASH_BASE not found in picorv_soc.h"; exit 1; }
    test -n "$app_entry_off" || { echo "check-irq: APP_ENTRY_ADDR not found (or no longer FLASH_BASE + const) in picorv_soc.h"; exit 1; }
    app_entry=$(printf '0x%x' $(($hdr_flash + $app_entry_off)))
    test -n "$fw_irq"   || { echo "check-irq: _irq_stub not found"; exit 1; }
    test -n "$fw_rst"   || { echo "check-irq: Reset_Handler not found"; exit 1; }
    test -n "$boot_rst" || { echo "check-irq: bootloader.elf _start not found"; exit 1; }
    test -n "$app_entry" || { echo "check-irq: APP_ENTRY_ADDR not found in picorv_soc.h"; exit 1; }
    test $(($fw_irq)) -eq $((0x$rtl_irq)) || { echo "PROGADDR_IRQ mismatch: fw _irq_stub $fw_irq vs rtl 0x$rtl_irq"; exit 1; }
    test $(($boot_rst)) -eq $((0x$rtl_rst)) || { echo "PROGADDR_RESET mismatch: bootloader _start $boot_rst vs rtl 0x$rtl_rst"; exit 1; }
    test $(($fw_rst)) -eq $(($app_entry)) || { echo "APP_ENTRY_ADDR mismatch: fw Reset_Handler $fw_rst vs picorv_soc.h $app_entry"; exit 1; }
    echo "check-irq: PROGADDR_IRQ=0x$rtl_irq matches _irq_stub; PROGADDR_RESET=0x$rtl_rst matches bootloader _start; APP_ENTRY_ADDR=$app_entry matches Reset_Handler"
}

check_flash() {
    top_off=$(grep -oP '^FLASH_OFFSET\s*\?=\s*\K\S+' ../Makefile)
    fw_off=$(grep -oP 'set\(FLASH_OFFSET\s+"\K[^"]+' CMakeLists.txt)
    rtl_bias=$(grep -oP 'FLASH_PHYS_BASE\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _)
    mcs_off=$(grep -oP 'set offset\s+\K0x[0-9a-fA-F]+' ../scripts/mcs.tcl)
    rtl_base=$(grep -oP 'localparam \[31:0\] FLASH_BASE\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _)
    ld_origin=$(grep -oP 'FLASH\s*\(rx\)\s*:\s*ORIGIN\s*=\s*\K0x[0-9a-fA-F]+' sdk/picorv_soc/linker/picorv_soc.ld)
    test -n "$top_off"   || { echo "check-flash: FLASH_OFFSET not found in ../Makefile"; exit 1; }
    test -n "$fw_off"    || { echo "check-flash: FLASH_OFFSET not found in fw/CMakeLists.txt"; exit 1; }
    test -n "$rtl_bias"  || { echo "check-flash: FLASH_PHYS_BASE not found in ../rtl/soc.v"; exit 1; }
    test -n "$mcs_off"   || { echo "check-flash: offset not found in ../scripts/mcs.tcl"; exit 1; }
    test -n "$rtl_base"  || { echo "check-flash: FLASH_BASE not found in ../rtl/soc.v"; exit 1; }
    test -n "$ld_origin" || { echo "check-flash: FLASH region ORIGIN not found in the linker script"; exit 1; }
    test $(($top_off))    -eq $(($fw_off))    || { echo "check-flash: FLASH_OFFSET mismatch: top-level Makefile $top_off vs fw/CMakeLists.txt $fw_off"; exit 1; }
    test $(($fw_off))     -eq $((0x$rtl_bias)) || { echo "check-flash: FLASH_OFFSET mismatch: fw/CMakeLists.txt $fw_off vs rtl/soc.v FLASH_PHYS_BASE 0x$rtl_bias"; exit 1; }
    test $(($fw_off))     -eq $(($mcs_off))    || { echo "check-flash: FLASH_OFFSET mismatch: fw/CMakeLists.txt $fw_off vs scripts/mcs.tcl offset $mcs_off"; exit 1; }
    test $((0x$rtl_base)) -eq $(($ld_origin))  || { echo "check-flash: flash window base mismatch: rtl/soc.v FLASH_BASE 0x$rtl_base vs linker FLASH origin $ld_origin"; exit 1; }
    echo "check-flash: FLASH_OFFSET=$fw_off agrees across the top-level Makefile, fw/CMakeLists.txt, rtl/soc.v's FLASH_PHYS_BASE and scripts/mcs.tcl; rtl/soc.v's FLASH_BASE=0x$rtl_base matches the linker script's FLASH origin $ld_origin"
}

# Pairs are <rtl/soc.v localparam>:<picorv_soc.h macro>; the names differ where
# the RTL names a decode signal and the header names a peripheral.
check_map() {
    obj=$1 cc=$2 inc=$3 cflags=$4
    mkdir -p "$obj"; out="$obj/check_map.c"
    echo '#include "picorv_soc.h"' > "$out"
    for pair in FLASH_BASE:FLASH_BASE BOOTROM_BASE:BOOTROM_BASE BRAM_BASE:BRAM_BASE \
                UART_BASE:UART_BASE LED_BASE:GPIO_BASE SW_BASE:SWITCH_BASE \
                BTN_BASE:BUTTON_BASE SPICFG_BASE:SPIMEM_BASE \
                BUSFAULT_BASE:BUSFAULT_BASE
    do
        rtl=${pair%%:*}; hdr=${pair##*:}
        v=$(grep -oP "localparam \[31:0\] $rtl\s*=\s*32'h\K[0-9a-fA-F_]+" ../rtl/soc.v | tr -d _)
        test -n "$v" || { echo "check-map: localparam $rtl not found in ../rtl/soc.v"; exit 1; }
        echo "_Static_assert($hdr == 0x${v}u, \"$hdr in picorv_soc.h != $rtl in rtl/soc.v\");" >> "$out"
    done
    $cc $cflags $inc -fsyntax-only "$out" || {
            echo "check-map: picorv_soc.h disagrees with rtl/soc.v's decode table (see above)" >&2
            exit 1
        }
    echo "check-map: picorv_soc.h matches rtl/soc.v for 9 region/peripheral bases"
}

case "${1:-}" in
    irq)   check_irq "$2" "$3" ;;
    flash) check_flash "$2" ;;
    map)   check_map "$2" "$3" "$4" "$5" ;;
    *) echo "usage: check.sh <irq|flash|map> <objdir> [tools...]" >&2; exit 2 ;;
esac