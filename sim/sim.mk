# ---- simulation -----------------------------------------------------------------

RTL     := $(ROOT)/rtl/vendor/picorv32.v   \
           $(ROOT)/rtl/vendor/spimemio.v   \
           $(ROOT)/rtl/vendor/simpleuart.v \
           $(ROOT)/rtl/bram.v              \
           $(ROOT)/rtl/bootrom.v           \
           $(ROOT)/rtl/flash_cache.v       \
           $(ROOT)/rtl/gpio_in.v           \
           $(ROOT)/rtl/busfault.v          \
           $(ROOT)/rtl/soc.v

SIMSRC  := $(RTL) $(ROOT)/sim/vendor/spiflash.v $(ROOT)/sim/tb_soc.v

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

sim:
	cmake -S $(ROOT)/fw -B $(FWOUT) \
	    -DCMAKE_TOOLCHAIN_FILE=$(ROOT)/fw/sdk/picorv-sdk-toolchain.cmake \
	    -DAPP=$(APP) -DFLASH_OFFSET=$(FLASH_OFFSET)
	cmake --build $(FWOUT) --target sim
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(SIMSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_soc -s tb_soc_sim \
	    -generic_top BOOTROM_INIT=$(FWOUT)/bootloader_sim.hex
	cd $(SIMDIR) && $(XSIM) tb_soc_sim --nolog --runall \
	    --testplusarg firmware=$(FWOUT)/firmware_sim.hex

# End-to-end UART ISP test: sync, identify, erase, program, verify, jump --
# see sim/tb_isp.v. +app/+applen hand it the same shrunken firmware image
# "make sim" already builds, so this needs no separate fw goal for that part.
simisp:
	cmake -S $(ROOT)/fw -B $(FWOUT) \
	    -DCMAKE_TOOLCHAIN_FILE=$(ROOT)/fw/sdk/picorv-sdk-toolchain.cmake \
	    -DAPP=$(APP) -DFLASH_OFFSET=$(FLASH_OFFSET)
	cmake --build $(FWOUT) --target sim
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(ISPSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_isp -s tb_isp_sim \
	    -generic_top BOOTROM_INIT=$(FWOUT)/bootloader_sim.hex
	cd $(SIMDIR) && $(XSIM) tb_isp_sim --nolog --runall \
	    --testplusarg app=$(FWOUT)/firmware_sim.hex \
	    --testplusarg applen=$$(stat -c%s $(FWOUT)/firmware_sim.bin)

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

.PHONY: sim simisp simcache simgpio simbusfault