# (Re)populate the Vivado GUI project from the same sources the headless flow
# uses, so vivado/picorv.xpr and scripts/build.tcl can never drift apart.
#
#   make project      or      vivado -mode batch -source scripts/project.tcl
#
# This script is the sole source of truth for the IDE project: picorv.xpr is
# generated, not tracked. Note that it CLEARS and re-adds sources_1, constrs_1
# and sim_1, so anything added through the IDE's Sources pane is discarded the
# next time it runs -- edit the file lists below instead.
#
# Idempotent: opens vivado/picorv.xpr if it exists, creates it otherwise, then
# replaces the fileset contents outright.
#
# The project lives in vivado/ rather than the repo root because Vivado always
# creates <project_dir>/<name>.{cache,hw,runs,sim,ip_user_files} beside the .xpr
# and offers no way to relocate them.

set root [file normalize [file join [file dirname [info script]] ..]]
set part xc7a35tcpg236-1
set xpr  $root/vivado/picorv.xpr

# Digilent's board files live in the user's board store, and create_project does
# not find them on its own -- without this, generating the project from scratch
# dies with "[Board 49-71] board_part definition was not found". Globbed rather
# than hardcoded so the Vivado version does not matter.
set board_repo [lindex [lsort -decreasing [glob -nocomplain \
    $::env(HOME)/.Xilinx/Vivado/*/xhub/board_store/xilinx_board_store]] 0]
if {$board_repo ne ""} {
    set_param board.repoPaths $board_repo
}

set rtl_files [list \
    $root/rtl/vendor/picorv32.v   \
    $root/rtl/vendor/spimemio.v   \
    $root/rtl/vendor/simpleuart.v \
    $root/rtl/bram.v              \
    $root/rtl/bootrom.v           \
    $root/rtl/flash_cache.v       \
    $root/rtl/gpio_in.v           \
    $root/rtl/busfault.v          \
    $root/rtl/soc.v               \
    $root/rtl/top.v               ]

set sim_files [list \
    $root/sim/vendor/spiflash.v \
    $root/sim/spiflash_rw.v     \
    $root/sim/tb_soc.v          \
    $root/sim/tb_gpio_in.v      \
    $root/sim/tb_busfault.v     \
    $root/sim/tb_isp.v          ]

set xdc_files [list $root/xdc/basys3.xdc]

if {[file exists $xpr]} {
    open_project $xpr
} else {
    file mkdir $root/vivado
    create_project picorv $root/vivado -part $part
}

set_property part $part [current_project]
# Cosmetic for this design -- every pin comes from xdc/basys3.xdc -- so a
# machine without Digilent's board files still gets a working project.
if {[catch {set_property board_part digilentinc.com:basys3:part0:1.2 \
                         [current_project]} msg]} {
    puts "WARNING: board_part not set ($msg)"
    puts "         harmless: all pin constraints come from xdc/basys3.xdc"
}
set_property target_language Verilog [current_project]

# Clear the filesets so re-running tracks file deletions, not just additions.
foreach fs {sources_1 constrs_1 sim_1} {
    set existing [get_files -quiet -of_objects [get_filesets $fs]]
    if {[llength $existing]} { remove_files -fileset $fs $existing }
}

add_files -fileset sources_1 -norecurse $rtl_files
add_files -fileset constrs_1 -norecurse $xdc_files
add_files -fileset sim_1     -norecurse $sim_files

set_property top top    [get_filesets sources_1]
set_property top tb_soc [get_filesets sim_1]

# BOOTROM_INIT is a string generic -- Vivado infers the string type from a
# plain NAME=value, so no embedded quotes belong here; a literal quote
# character would land inside the path and break $readmemh.
#
# sources_1 (synth_1) builds the real hardware image; relative to the
# synth_1 run directory (vivado/picorv.runs/synth_1), three levels below the
# repo root.
set_property generic {BOOTROM_INIT=../../../build/fw/bootloader.hex} \
             [get_filesets sources_1]

# The flash model takes its image through a plusarg, and sim_1 takes the
# shrunken sim bootloader through this same generic. Both are relative to
# xsim's run directory (vivado/picorv.sim/sim_1/behav/xsim) so the .xpr stays
# portable -- that is five levels below the repo root. Run "make sim" first;
# the GUI does not build the firmware, and a wrong path here fails silently
# as an empty flash/ROM.
set_property generic {BOOTROM_INIT=../../../../../build/fw/bootloader_sim.hex} \
             [get_filesets sim_1]
set_property -name {xsim.simulate.xsim.more_options} \
             -value {-testplusarg firmware=../../../../../build/fw/firmware_sim.hex} \
             -objects [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]

update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

puts "=========================================="
puts "  project: [get_property NAME [current_project]]  part [get_property PART [current_project]]"
puts "  synth top: [get_property top [get_filesets sources_1]]"
puts "  sim   top: [get_property top [get_filesets sim_1]]"
puts "  sources  : [llength [get_files -of_objects [get_filesets sources_1]]]"
puts "  constrs  : [llength [get_files -of_objects [get_filesets constrs_1]]]"
puts "=========================================="

close_project
