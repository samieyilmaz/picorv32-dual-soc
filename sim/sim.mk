# ---- simulation -----------------------------------------------------------------

RTL     := $(ROOT)/rtl/vendor/picorv32.v          \
           $(ROOT)/rtl/vendor/spimemio.v          \
           $(ROOT)/rtl/vendor/simpleuart.v        \
           $(ROOT)/rtl/mem/bram.v          \
           $(ROOT)/rtl/soc/bootrom.v         \
           $(ROOT)/rtl/flash/flash_cache.v \
           $(ROOT)/rtl/bus/arb_flash.v       \
           $(ROOT)/rtl/bus/arb2.v          \
           $(ROOT)/rtl/bus/arb3.v            \
           $(ROOT)/rtl/dma/dma.v           \
           $(ROOT)/rtl/soc/ipc.v             \
           $(ROOT)/rtl/gpio/gpio.v         \
           $(ROOT)/rtl/soc/busfault.v        \
           $(ROOT)/rtl/seg7/seg7.v         \
           $(ROOT)/rtl/spi/spi_master.v    \
           $(ROOT)/rtl/i2c/i2c_master.v    \
           $(ROOT)/rtl/soc/tile.v            \
           $(ROOT)/rtl/boot/bootfsm.v      \
           $(ROOT)/rtl/soc/soc.v

# End-to-end UART ISP test: the real RTL plus the bitbang-SPI flash model
# (NOT the vendor spiflash, which only supports spimemio's own sequencing)
# and its testbench.
ISPSRC  := $(RTL) $(ROOT)/sim/flash/spiflash_rw.v $(ROOT)/sim/soc/tb_isp.v

# Standalone testbench for the flash cache alone, against a trivial
# behavioural stand-in for spimemio (built into the testbench) -- no soc.v,
# no firmware build.
CACHESRC := $(ROOT)/rtl/flash/flash_cache.v $(ROOT)/sim/flash/tb_flash_cache.v

# Standalone testbench for the flash miss arbiter: two real flash_caches
# sharing a behavioural spimemio stand-in (built into the testbench) through
# rtl/bus/arb_flash.v -- no soc.v, no firmware build.
ARBSRC := $(ROOT)/rtl/flash/flash_cache.v $(ROOT)/rtl/bus/arb_flash.v $(ROOT)/sim/bus/tb_arb_flash.v

# Standalone testbench for the generic GPIO block (rtl/gpio/gpio.v) alone -- no
# soc.v, no firmware build.
GPIOSRC := $(ROOT)/rtl/gpio/gpio.v $(ROOT)/sim/gpio/tb_gpio.v

# Standalone testbench for the bus-fault recorder alone -- no soc.v, no
# firmware build.
BUSFAULTSRC := $(ROOT)/rtl/soc/busfault.v $(ROOT)/sim/soc/tb_busfault.v

# Standalone testbench for the 7-segment display block alone -- no soc.v,
# no firmware build.
SEG7SRC := $(ROOT)/rtl/seg7/seg7.v $(ROOT)/sim/seg7/tb_seg7.v

# Standalone testbench for the SPI master alone -- no soc.v, no firmware
# build.
SPISRC := $(ROOT)/rtl/spi/spi_master.v $(ROOT)/sim/spi/tb_spi_master.v

# Randomised stress for the same block's RX burst path (see its header).
SPISTRESSSRC := $(ROOT)/rtl/spi/spi_master.v $(ROOT)/sim/spi/tb_spi_stress.v

# Standalone testbenches for the 3-master arbiter and the DMA engine -- no
# soc.v, no firmware build.
ARB3SRC := $(ROOT)/rtl/bus/arb3.v $(ROOT)/sim/bus/tb_arb3.v
DMASRC  := $(ROOT)/rtl/dma/dma.v $(ROOT)/sim/dma/tb_dma.v

# Standalone testbench for the I2C master alone -- no soc.v, no firmware
# build.
I2CSRC := $(ROOT)/rtl/i2c/i2c_master.v $(ROOT)/sim/i2c/tb_i2c_master.v

# Standalone testbench for the IPC block and the shared-slave arbiter: two
# bus-functional masters through rtl/bus/arb2.v into rtl/soc/ipc.v, plus a second
# arb2 in front of a stalling slave model and a third in front of rtl/gpio/gpio.v
# -- no soc.v, no firmware build.
IPCSRC := $(ROOT)/rtl/bus/arb2.v $(ROOT)/rtl/soc/ipc.v $(ROOT)/rtl/gpio/gpio.v $(ROOT)/sim/soc/tb_ipc.v

# Two-core test on the real SoC (the dualcore example images, see
# sim/soc/tb_dual.v): the same RTL as simisp plus the flash model.
DUALSRC := $(RTL) $(ROOT)/sim/flash/spiflash_rw.v $(ROOT)/sim/sdcard/sdcard_model.v $(ROOT)/sim/soc/tb_dual.v

# One iverilog compile + vvp run per testbench. $(1) = top module, $(2) = source
# list, $(3) = extra iverilog flags. IVFLAGS (Makefile) picks the language level; the testbenches use
# SystemVerilog-ish conveniences; the RTL itself is plain Verilog-2001. Output
# lands in $(SIMDIR) so the .vcd files a "+vcd" run dumps (cwd-relative) stay
# out of the source tree.
define run_sim
	@mkdir -p $(SIMDIR)
	$(IVERILOG) $(IVFLAGS) -Wall -s $(1) -o $(SIMDIR)/$(1).vvp $(3) $(2)
	cd $(SIMDIR) && $(VVP) -n $(1).vvp
endef

# End-to-end UART ISP test: sync, identify, erase, program, verify, jump --
# see sim/soc/tb_isp.v. The uploaded "app" is a synthetic byte pattern generated
# inside the testbench itself, not a compiled program, so this needs no
# firmware build beyond the one trampoline ROM image (real hardware timing
# -- the ISP protocol itself is rtl/boot/bootfsm.v's, running on the real SoC at
# 1 Mbaud) it boots through.
#
# Run under Verilator, not iverilog: this test simulates ~200 ms of the whole
# SoC and takes ~8 s compiled, versus 12+ minutes without finishing in
# iverilog. --timing is what lets the testbench's #delays / @(posedge clk)
# run; the image path is a string parameter of the top-level testbench, set
# with -G (the counterpart of xelab's -generic_top). Warnings are non-fatal:
# the RTL is not lint-clean under Verilator's stricter rules and that is not
# what this test is about.
simisp:
	$(FW_CONFIGURE)
	$(FW_BUILD) trampoline_image
	@mkdir -p $(SIMDIR)
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style \
	    --top-module tb_isp -GBOOTROM_INIT=\"$(FWOUT)/trampoline.hex\" \
	    --Mdir $(SIMDIR)/tb_isp_vl -o tb_isp $(ISPSRC)
	cd $(SIMDIR) && ./tb_isp_vl/tb_isp

# Two-core test: boots the real SoC straight into the app (the app image goes
# into the flash model, the first ROM words jump to it -- sim/soc/tb_dual.v says
# why) and runs five images on one Verilator build: dualcore (core 1 writes
# the mailbox RAM and sends a FIFO word, and uses the peripheral it was given),
# dualcore_stop (core 1 stopped in the middle of an SPI byte), dualcore_own
# (peripheral ownership, interrupt routing, the GPIO aliases) and
# dualcore_sync (the upper API layer; the 20000 mutex counter) and dualcore_dma
# (the DMA engine on both cores, with an SD block from the modelled card). The test needs
# variable addresses of the dualcore and dualcore_sync images, which it reads
# from the link map: symaddr gives the hex address of a symbol without the 0x.
symaddr = $$(awk '$$2 == "$(2)" && $$1 ~ /^0x/ { sub(/^0x/, "", $$1); print $$1; exit }' $(FWOUT)/$(1).map)

simdual:
	$(FW_CONFIGURE)
	$(FW_BUILD) trampoline_image
	$(FW_BUILD) dualcore_image
	$(FW_BUILD) dualcore_stop_image
	$(FW_BUILD) dualcore_own_image
	$(FW_BUILD) dualcore_sync_image
	$(FW_BUILD) dualcore_dma_image
	@mkdir -p $(SIMDIR)
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style \
	    --top-module tb_dual -GBOOTROM_INIT=\"$(FWOUT)/trampoline.hex\" \
	    --Mdir $(SIMDIR)/tb_dual_vl -o tb_dual $(DUALSRC)
	cd $(SIMDIR) && ./tb_dual_vl/tb_dual +MODE=0 +APP=$(FWOUT)/dualcore.hex \
	    +PRIV=$(call symaddr,dualcore,dc_private) \
	    +PATTERN=$(call symaddr,dualcore,dc_pattern) \
	    +SHINIT=$(call symaddr,dualcore,dc_shared_init)
	cd $(SIMDIR) && ./tb_dual_vl/tb_dual +MODE=1 +APP=$(FWOUT)/dualcore_stop.hex
	cd $(SIMDIR) && ./tb_dual_vl/tb_dual +MODE=2 +APP=$(FWOUT)/dualcore_own.hex
	cd $(SIMDIR) && ./tb_dual_vl/tb_dual +MODE=3 +APP=$(FWOUT)/dualcore_sync.hex \
	    +CNT=$(call symaddr,dualcore_sync,dc_counter)
	cd $(SIMDIR) && ./tb_dual_vl/tb_dual +MODE=4 +APP=$(FWOUT)/dualcore_dma.hex

simcache:
	$(call run_sim,tb_flash_cache,$(CACHESRC),)

simarb:
	$(call run_sim,tb_arb_flash,$(ARBSRC),)

simgpio:
	$(call run_sim,tb_gpio,$(GPIOSRC),)

simbusfault:
	$(call run_sim,tb_busfault,$(BUSFAULTSRC),)

simseg7:
	$(call run_sim,tb_seg7,$(SEG7SRC),)

simspi:
	$(call run_sim,tb_spi_master,$(SPISRC),)
	$(call run_sim,tb_spi_stress,$(SPISTRESSSRC),)

simarb3:
	$(call run_sim,tb_arb3,$(ARB3SRC),)

simdma:
	$(call run_sim,tb_dma,$(DMASRC),)

simi2c:
	$(call run_sim,tb_i2c_master,$(I2CSRC),)

simipc:
	$(call run_sim,tb_ipc,$(IPCSRC),)

# Host-side test of the REAL fw/devices/sdspi/sdspi.c (no RISC-V toolchain,
# no Verilator): the driver is compiled unmodified with the host gcc against
# the mock headers in sim/sdcard/host/, which shadow the SDK headers and wire SPI1
# to a software SD card in SPI mode (sim/sdcard/sdspi_host_test.c). It checks the
# sequential-read stream -- the open CMD18 -- against a card that enforces
# the host-side rules, because the RTL simulation has no SD model.
simsd:
	mkdir -p $(SIMDIR)
	gcc -std=c11 -Wall -Wextra -Werror -O1 -I$(ROOT)/sim/sdcard/host \
	    -I$(ROOT)/fw/devices/sdspi -o $(SIMDIR)/sdspi_host_test \
	    $(ROOT)/sim/sdcard/sdspi_host_test.c $(ROOT)/fw/devices/sdspi/sdspi.c
	$(SIMDIR)/sdspi_host_test

.PHONY: simisp simdual simcache simarb simarb3 simdma simgpio simbusfault simseg7 simspi simi2c simipc simsd
