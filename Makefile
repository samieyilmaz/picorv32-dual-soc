# PicoRV32 QSPI boot-to-BRAM SoC for the Digilent Basys 3.
#
#   make firmware   build the RISC-V payload (APP=<name> selects fw/apps/<name>)
#   make bootloader build the UART ISP bootloader that runs at every reset
#   make sim        run the boot-ROM -> app functional test in xsim
#   make simisp     run the end-to-end UART programming test in xsim
#   make simcache   run the standalone flash-cache unit test in xsim
#   make simgpio    run the standalone gpio_in unit test in xsim
#   make simbusfault run the standalone busfault unit test in xsim
#   make bit        synthesise, implement, write build/top.bit
#   make mcs        pack bitstream + payload into build/top.mcs
#   make program    write the flash over JTAG (JP1 must be set to QSPI)
#   make isp        reprogram the app over UART (PORT=/dev/ttyUSB1)
#
# This file holds the configuration surface -- tool paths, tunables (APP,
# PORT, FLASH_OFFSET) and output directories -- plus the default goal and
# the utility rules (clean/distclean) below. Rule bodies and source
# inventories for each domain live in fragments alongside the sources they
# orchestrate: sim/sim.mk, fw/build.mk and scripts/hw.mk, each of which owns
# its own .PHONY list. Making "all" the first rule here keeps it the default
# goal even though the fragments come after.
.DEFAULT_GOAL := all

all: firmware bit
.PHONY: all

VIVADO_DIR ?= $(HOME)/prog/xilinx/2026.1/Vivado
VIVADO     ?= $(VIVADO_DIR)/bin/vivado
XVLOG      ?= $(VIVADO_DIR)/bin/xvlog
XELAB      ?= $(VIVADO_DIR)/bin/xelab
XSIM       ?= $(VIVADO_DIR)/bin/xsim

# Physical flash offset of the payload -- the +2MB bias in rtl/soc.v's
# FLASH_PHYS_BASE parameter, restated here because Vivado's non-project flow
# (scripts/mcs.tcl) and fw/CMakeLists.txt each need their own copy. The
# firmware's check-flash target cross-checks this against rtl/soc.v,
# scripts/mcs.tcl, fw/CMakeLists.txt and the FLASH origin in
# fw/sdk/picorv_soc/linker/picorv_soc.ld.
FLASH_OFFSET ?= 0x200000

# Which fw/apps/<name>/ program firmware.elf is built from. "make mcs program
# APP=switches" flashes a different app without touching this Makefile.
APP ?= blink

# Serial port the ISP tool talks to. "make isp PORT=..." overrides it.
PORT ?= /dev/ttyUSB1

ROOT    := $(CURDIR)
BUILD   := $(ROOT)/build
SIMDIR  := $(BUILD)/sim
FWOUT   := $(BUILD)/fw

# ---- rule fragments ---------------------------------------------------------

include sim/sim.mk
include fw/build.mk
include scripts/hw.mk

# ---- utility ----------------------------------------------------------------

$(BUILD):
	mkdir -p $(BUILD)

# $(FWOUT) doubles as the CMake build tree for the firmware, and holds every
# image the sim/mcs/isp flows read, so removing it cleans both in one step.
clean:
	rm -rf $(FWOUT) $(SIMDIR)

distclean: clean
	rm -rf $(BUILD)

.PHONY: clean distclean