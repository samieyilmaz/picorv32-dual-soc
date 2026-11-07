# ---- simulation -----------------------------------------------------------------

RTL     := $(ROOT)/rtl/vendor/picorv32.v   \
           $(ROOT)/rtl/vendor/spimemio.v   \
           $(ROOT)/rtl/vendor/simpleuart.v \
           $(ROOT)/rtl/bram.v              \
           $(ROOT)/rtl/bootrom.v           \
           $(ROOT)/rtl/flash_cache.v       \
           $(ROOT)/rtl/gpio_in.v           \
           $(ROOT)/rtl/busfault.v          \
           $(ROOT)/rtl/seg7.v              \
           $(ROOT)/rtl/spi_master.v        \
           $(ROOT)/rtl/gpio_out.v          \
           $(ROOT)/rtl/i2c_master.v        \
           $(ROOT)/rtl/soc.v

# End-to-end UART ISP test: the real RTL plus the bitbang-SPI flash model
# (NOT the vendor spiflash, which only supports spimemio's own sequencing)
# and its testbench.
ISPSRC  := $(RTL) $(ROOT)/sim/spiflash_rw.v $(ROOT)/sim/tb_isp.v

# Standalone testbench for the flash cache alone, against a trivial
# behavioural stand-in for spimemio (built into the testbench) -- no soc.v,
# no firmware build.
CACHESRC := $(ROOT)/rtl/flash_cache.v $(ROOT)/sim/tb_flash_cache.v

# Standalone testbench for the switch/button GPIO input block alone -- no
# soc.v, no firmware build.
GPIOSRC := $(ROOT)/rtl/gpio_in.v $(ROOT)/sim/tb_gpio_in.v

# Standalone testbench for the bus-fault recorder alone -- no soc.v, no
# firmware build.
BUSFAULTSRC := $(ROOT)/rtl/busfault.v $(ROOT)/sim/tb_busfault.v

# Standalone testbench for the 7-segment display block alone -- no soc.v,
# no firmware build.
SEG7SRC := $(ROOT)/rtl/seg7.v $(ROOT)/sim/tb_seg7.v

# Standalone testbench for the SPI master alone -- no soc.v, no firmware
# build.
SPISRC := $(ROOT)/rtl/spi_master.v $(ROOT)/sim/tb_spi_master.v

# Standalone testbench for the GPIO output block alone (JA_GPIO/JB_GPIO) --
# no soc.v, no firmware build.
GPIOOUTSRC := $(ROOT)/rtl/gpio_out.v $(ROOT)/sim/tb_gpio_out.v

# Standalone testbench for the I2C master alone -- no soc.v, no firmware
# build.
I2CSRC := $(ROOT)/rtl/i2c_master.v $(ROOT)/sim/tb_i2c_master.v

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
# see sim/tb_isp.v. The uploaded "app" is a synthetic byte pattern generated
# inside the testbench itself, not a compiled program, so this needs no
# firmware build beyond the one bootloader image (real hardware timing --
# there is no separate sim-timing bootloader build any more) it boots from.
#
# Run under Verilator, not iverilog: this test simulates ~480 ms of the whole
# SoC (a real PicoRV32 running the real bootloader at 1 Mbaud) and takes
# ~8 s compiled, versus 12+ minutes without finishing in iverilog. --timing
# is what lets the testbench's #delays / @(posedge clk) run; the image path
# is a string parameter of the top-level testbench, set with -G (the
# counterpart of xelab's -generic_top). Warnings are non-fatal: the RTL is
# not lint-clean under Verilator's stricter rules and that is not what this
# test is about.
simisp:
	$(FW_CONFIGURE)
	$(FW_BUILD) bootloader
	@mkdir -p $(SIMDIR)
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style \
	    --top-module tb_isp -GBOOTROM_INIT=\"$(FWOUT)/bootloader.hex\" \
	    --Mdir $(SIMDIR)/tb_isp_vl -o tb_isp $(ISPSRC)
	cd $(SIMDIR) && ./tb_isp_vl/tb_isp

simcache:
	$(call run_sim,tb_flash_cache,$(CACHESRC),)

simgpio:
	$(call run_sim,tb_gpio_in,$(GPIOSRC),)

simbusfault:
	$(call run_sim,tb_busfault,$(BUSFAULTSRC),)

simseg7:
	$(call run_sim,tb_seg7,$(SEG7SRC),)

simspi:
	$(call run_sim,tb_spi_master,$(SPISRC),)

simgpioout:
	$(call run_sim,tb_gpio_out,$(GPIOOUTSRC),)

simi2c:
	$(call run_sim,tb_i2c_master,$(I2CSRC),)

.PHONY: simisp simcache simgpio simbusfault simseg7 simspi simgpioout simi2c
