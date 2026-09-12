# PicoRV32 QSPI boot-to-BRAM SoC for the Digilent Basys 3.
#
#   make project    (re)populate the Vivado GUI project vivado/picorv.xpr
#   make gui        open that project in the Vivado IDE
#   make firmware   build the RISC-V payload (APP=<name> selects fw/apps/<name>)
#   make bootloader build the UART ISP bootloader that runs at every reset
#   make sim        run the boot-ROM -> app functional test in xsim
#   make simisp     run the end-to-end UART programming test in xsim
#   make simgpio    run the standalone gpio_in unit test in xsim
#   make simbusfault run the standalone busfault unit test in xsim
#   make bit        synthesise, implement, write build/top.bit
#   make mcs        pack bitstream + payload into build/top.mcs
#   make program    write the flash over JTAG (JP1 must be set to QSPI)
#   make isp        reprogram the app over UART (PORT=/dev/ttyUSB1)

VIVADO_DIR ?= $(HOME)/prog/xilinx/2026.1/Vivado
VIVADO     ?= $(VIVADO_DIR)/bin/vivado
XVLOG      ?= $(VIVADO_DIR)/bin/xvlog
XELAB      ?= $(VIVADO_DIR)/bin/xelab
XSIM       ?= $(VIVADO_DIR)/bin/xsim

# Physical flash offset of the payload -- the +2MB bias in rtl/soc.v's
# FLASH_PHYS_BASE parameter, restated here because Vivado's non-project flow
# (scripts/mcs.tcl) and fw/Makefile each need their own copy. "make -C fw
# check-flash" cross-checks this against rtl/soc.v, scripts/mcs.tcl, fw/Makefile
# and the FLASH origin in fw/device/picorv_soc/linker/picorv_soc.ld.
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
VIVDIR  := $(ROOT)/vivado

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

.PHONY: all project gui firmware bootloader sim simisp simcache simgpio simbusfault bit mcs program isp check clean distclean

all: firmware bit

# The GUI project reads the same rtl/, sim/ and xdc/ files as scripts/build.tcl,
# so the two flows cannot drift apart.
project: | $(VIVDIR)
	cd $(VIVDIR) && $(VIVADO) -mode batch -nojournal -nolog \
	    -source $(ROOT)/scripts/project.tcl

# Launched from inside vivado/ so Vivado's .Xil scratch directory lands there
# rather than in the repo root. Creates the project first if it does not exist.
gui: $(VIVDIR)/picorv.xpr
	cd $(VIVDIR) && $(VIVADO) picorv.xpr

$(VIVDIR)/picorv.xpr:
	$(MAKE) project

firmware:
	$(MAKE) -C fw FLASH_OFFSET=$(FLASH_OFFSET) OBJDIR=$(FWOUT) APP=$(APP)

# The UART ISP bootloader that runs at every reset, baked into the bitstream
# as the boot ROM's initial content (rtl/bootrom.v, BOOTROM_INIT).
bootloader:
	$(MAKE) -C fw bootloader FLASH_OFFSET=$(FLASH_OFFSET) OBJDIR=$(FWOUT)

check:
	$(MAKE) -C fw check OBJDIR=$(FWOUT)

# ---- simulation -------------------------------------------------------------

sim:
	$(MAKE) -C fw sim bootloader_sim FLASH_OFFSET=$(FLASH_OFFSET) OBJDIR=$(FWOUT)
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
	$(MAKE) -C fw sim bootloader_sim FLASH_OFFSET=$(FLASH_OFFSET) OBJDIR=$(FWOUT)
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

# ---- hardware ---------------------------------------------------------------

bit: bootloader | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log build.log \
	    -source $(ROOT)/scripts/build.tcl

mcs: firmware | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log mcs.log \
	    -source $(ROOT)/scripts/mcs.tcl -tclargs $(FLASH_OFFSET)

program: | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log program.log \
	    -source $(ROOT)/scripts/program.tcl

# Reprogram just the app region over UART, without touching the bitstream.
# Press btnC (or PROG) when prompted so the bootloader's 2 s window opens.
isp: firmware
	python3 $(ROOT)/scripts/isp.py --port $(PORT) $(FWOUT)/firmware.bin

$(BUILD):
	mkdir -p $(BUILD)

$(VIVDIR):
	mkdir -p $(VIVDIR)

clean:
	$(MAKE) -C fw clean OBJDIR=$(FWOUT)
	rm -rf $(SIMDIR)

# Removes every generated file. Nothing under vivado/ is tracked -- the whole
# directory is rebuilt by "make project".
distclean: clean
	rm -rf $(BUILD) $(VIVDIR)
