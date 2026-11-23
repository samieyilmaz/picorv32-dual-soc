# Dual-core PicoRV32 QSPI execute-in-place SoC for the Digilent Basys 3.
#
#   make            firmware + the open-source bitstream ("make bit" uses Vivado instead)
#   make firmware   build every fw/examples/<name> program + the trampoline ROM image
#   make trampoline_image build the boot ROM image (the ISP protocol itself
#                   lives in rtl/bootfsm.v -- fw/boot/ is only the trampoline)
#   make simisp     run the end-to-end UART programming test
#   make simcache   run the standalone flash-cache unit test
#   make simarb     run the standalone flash miss arbiter unit test
#   make simgpio    run the standalone gpio_in unit test
#   make simbusfault run the standalone busfault unit test
#   make simseg7    run the standalone 7-segment unit test
#   make simspi     run the standalone SPI master unit test
#   make simgpioout run the standalone GPIO output unit test
#   make simi2c     run the standalone I2C master unit test
#   make simipc     run the standalone IPC block + shared-slave arbiter unit test
#   make simarb3    run the standalone 3-master arbiter unit test
#   make simdma     run the standalone DMA engine unit test
#   make simdual    run both cores on the real SoC (the dualcore example images)
#   make simsd      run the real sdspi.c driver against a software SD card on the host
#   make bit        synthesise, implement, write build/top.bit
#   make ossbit     synthesise + implement with open-source tools, write build/top_oss.bit
#   make ossprogram load build/top_oss.bit over JTAG (volatile -- flash untouched)
#   make ossflash   write build/top_oss.bit to flash (see flow/oss/oss.mk first)
#   make mcs        pack the BITSTREAM ALONE into build/top.mcs
#   make program    write the flash over JTAG (JP1 must be set to QSPI) --
#                   bitstream only; firmware is the bootloader's job (make isp)
#   make isp        upload the app over UART (PORT=/dev/ttyUSB1)
#   make ispclear   erase the app region only over UART (board stays bootable)
#   make ispwipe    erase the WHOLE flash chip over UART (bitstream included; JTAG after)
#   make docs       build the documentation site (docs/ + mkdocs.yml) into build/site/
#   make docs-serve serve the documentation with live reload on http://127.0.0.1:8000
#   make docs-offline  the same site as build/picorv-docs.zip, to open from files (a phone)
#
# This file holds the configuration surface -- tool paths, tunables (APP,
# PORT, FLASH_OFFSET), output directories and the FW_CONFIGURE/FW_BUILD cmake
# invocations shared with sim/sim.mk -- plus the firmware targets,
# the default goal and the utility rules (clean/distclean) below. Rule
# bodies and source inventories for the other domains live in fragments
# alongside the sources they orchestrate: sim/sim.mk, flow/vivado/vivado.mk,
# flow/oss/oss.mk and tools/isp.mk, each of which owns its own .PHONY list.
# Making "all" the first rule here keeps it the default goal even though the
# fragments come after. It builds the open-source bitstream, which needs no
# Vivado; the Vivado flow stays available as "make bit mcs program".
.DEFAULT_GOAL := all

all: firmware ossbit
.PHONY: all

VIVADO_DIR ?= $(HOME)/prog/xilinx/2026.1/Vivado
VIVADO     ?= $(VIVADO_DIR)/bin/vivado

# Simulation uses Icarus Verilog (unit tests) and Verilator (the long full-SoC
# simisp test), not Vivado's xsim.
IVERILOG   ?= iverilog
IVFLAGS    ?= -g2005
VVP        ?= vvp
VERILATOR  ?= verilator

# Physical flash offset of the payload -- the +2MB bias in rtl/soc.v's
# FLASH_PHYS_BASE parameter, restated here because fw/CMakeLists.txt (and
# through it the byte-mode app hex images the flash-model sims load) needs
# its own copy. JTAG never touches this region (flow/vivado/mcs.tcl is
# bitstream-only), so the mcs flow has no reason to know the value.
# rtl/soc.v's parameter and the app linker script stay at 0x200000
# regardless, so any other value would desync the two: refuse rather than
# ship that.
FLASH_OFFSET ?= 0x200000
ifneq ($(FLASH_OFFSET),0x200000)
$(error FLASH_OFFSET=$(FLASH_OFFSET): not supported -- the SoC maps the app window at 0x200000 (rtl/soc.v FLASH_PHYS_BASE, picorv_soc.ld) and the fw hex images assume it)
endif

# Which fw/examples/<name>/ program "make isp" uploads before it. Each
# example builds its own <name>.bin, so no generic firmware.bin exists for
# APP changes to overwrite; this only names the one isp acts on.
APP ?= blink

# Serial port the ISP tool talks to. "make isp PORT=..." overrides it.
PORT ?= /dev/ttyUSB1

ROOT    := $(CURDIR)
BUILD   := $(ROOT)/build
SIMDIR  := $(BUILD)/sim
FWOUT   := $(BUILD)/fw

# The RISC-V firmware build lives in fw/ as a CMake project. The reusable
# platform -- CMakeLists.txt, cmake/picorv-sdk-toolchain.cmake,
# cmake/picorv-sdk.cmake, tools/bin2hex.py -- lives together in fw/sdk/; these configure the whole tree into $(FWOUT) and
# then drive it with cmake --build, so every image (elf/bin/hex/dis) lands in
# $(FWOUT) exactly where the sim, mcs and isp flows expect it. Defined here
# (not in a fw/ fragment) since sim/sim.mk drives the same "sim" target too.
#
# CMake is not safe to run twice concurrently on one build tree, and
# "make -j" will: `all` is firmware + ossbit, whose trampoline_image prerequisite
# both cmake the same $(FWOUT). Every invocation therefore takes a lock file
# inside the tree (flock waits, so the second simply runs after the first);
# the mkdir covers the very first run, before the directory exists.
FW_CONFIGURE = mkdir -p $(FWOUT) && flock $(FWOUT)/.cmake.lock \
    cmake -S $(ROOT)/fw -B $(FWOUT) \
    -DCMAKE_TOOLCHAIN_FILE=$(ROOT)/fw/sdk/cmake/picorv-sdk-toolchain.cmake \
    -DAPP=$(APP) -DFLASH_OFFSET=$(FLASH_OFFSET)
FW_BUILD     = flock $(FWOUT)/.cmake.lock cmake --build $(FWOUT) --target

firmware:
	$(FW_CONFIGURE)
	$(FW_BUILD) firmware

# The trampoline boot ROM image (fw/boot/trampoline.S): the trampoline plus
# core 1's stub, ~40 words, no C -- the whole bootloader-side firmware there
# is. The ISP protocol itself lives in rtl/bootfsm.v.
trampoline_image:
	$(FW_CONFIGURE)
	$(FW_BUILD) trampoline_image

.PHONY: firmware trampoline_image

# ---- rule fragments ---------------------------------------------------------

include sim/sim.mk
include flow/vivado/vivado.mk
include flow/oss/oss.mk
include tools/isp.mk

# ---- documentation site -------------------------------------------------------
# docs/*.md (English) and docs/*.tr.md (Turkish) built by MkDocs Material into
# build/site/. The block diagrams are generated from tools/docs/diagrams.py.
# The tools live in a venv under build/, created on first use.
DOCS_VENV := $(BUILD)/docs-venv
MKDOCS    := NO_MKDOCS_2_WARNING=1 $(DOCS_VENV)/bin/mkdocs

$(DOCS_VENV)/bin/mkdocs: tools/docs/requirements.txt | $(BUILD)
	python3 -m venv $(DOCS_VENV)
	$(DOCS_VENV)/bin/pip install -q -r tools/docs/requirements.txt
	touch $@

docs-diagrams:
	python3 tools/docs/diagrams.py

docs: $(DOCS_VENV)/bin/mkdocs docs-diagrams
	$(MKDOCS) build --strict

docs-serve: $(DOCS_VENV)/bin/mkdocs docs-diagrams
	$(MKDOCS) serve

# The site as files that open without a server: .html links, embedded search,
# no web font, no CDN. Unzip build/picorv-docs.zip and open picorv-docs/index.html.
docs-offline: $(DOCS_VENV)/bin/mkdocs docs-diagrams
	python3 tools/docs/offline_config.py
	$(MKDOCS) build -f $(BUILD)/mkdocs-offline.yml --strict
	python3 tools/docs/offline_pack.py

.PHONY: docs docs-diagrams docs-serve docs-offline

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