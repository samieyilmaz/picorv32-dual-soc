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

# End-to-end UART ISP test: sync, identify, erase, program, verify, jump --
# see sim/tb_isp.v. The uploaded "app" is a synthetic byte pattern generated
# inside the testbench itself, not a compiled program, so this needs no
# firmware build beyond the one bootloader image (real hardware timing --
# there is no separate sim-timing bootloader build any more) it boots from.
simisp:
	$(FW_CONFIGURE)
	$(FW_BUILD) bootloader
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(ISPSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_isp -s tb_isp_sim \
	    -generic_top BOOTROM_INIT=$(FWOUT)/bootloader.hex
	cd $(SIMDIR) && $(XSIM) tb_isp_sim --nolog --runall

simcache:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(CACHESRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_flash_cache -s tb_flash_cache_sim
	cd $(SIMDIR) && $(XSIM) tb_flash_cache_sim --nolog --runall

simgpio:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(GPIOSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_gpio_in -s tb_gpio_in_sim
	cd $(SIMDIR) && $(XSIM) tb_gpio_in_sim --nolog --runall

simbusfault:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(BUSFAULTSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_busfault -s tb_busfault_sim
	cd $(SIMDIR) && $(XSIM) tb_busfault_sim --nolog --runall

simseg7:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(SEG7SRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_seg7 -s tb_seg7_sim
	cd $(SIMDIR) && $(XSIM) tb_seg7_sim --nolog --runall

simspi:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(SPISRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_spi_master -s tb_spi_master_sim
	cd $(SIMDIR) && $(XSIM) tb_spi_master_sim --nolog --runall

simgpioout:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(GPIOOUTSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_gpio_out -s tb_gpio_out_sim
	cd $(SIMDIR) && $(XSIM) tb_gpio_out_sim --nolog --runall

simi2c:
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(I2CSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_i2c_master -s tb_i2c_master_sim
	cd $(SIMDIR) && $(XSIM) tb_i2c_master_sim --nolog --runall

.PHONY: simisp simcache simgpio simbusfault simseg7 simspi simgpioout simi2c