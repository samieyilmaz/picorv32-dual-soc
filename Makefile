# PicoRV32 QSPI boot-to-BRAM SoC for the Digilent Basys 3.
#
#   make project    (re)populate the Vivado GUI project vivado/picorv.xpr
#   make gui        open that project in the Vivado IDE
#   make firmware   build the RISC-V payload (APP=<name> selects fw/apps/<name>)
#   make sim        run the boot-to-BRAM functional test in xsim
#   make simgpio    run the standalone gpio_in unit test in xsim
#   make bit        synthesise, implement, write build/top.bit
#   make mcs        pack bitstream + payload into build/top.mcs
#   make program    write the flash over JTAG (JP1 must be set to QSPI)

VIVADO_DIR ?= $(HOME)/prog/xilinx/2026.1/Vivado
VIVADO     ?= $(VIVADO_DIR)/bin/vivado
XVLOG      ?= $(VIVADO_DIR)/bin/xvlog
XELAB      ?= $(VIVADO_DIR)/bin/xelab
XSIM       ?= $(VIVADO_DIR)/bin/xsim

# Physical flash offset of the payload. Must stay in step with the +2MB window
# bias in rtl/soc.v and the FLASH origin in fw/device/picorv_soc/linker/picorv_soc.ld.
FLASH_OFFSET ?= 0x200000

# Which fw/apps/<name>/ program firmware.elf is built from. "make mcs program
# APP=switches" flashes a different app without touching this Makefile.
APP ?= blink

ROOT    := $(CURDIR)
BUILD   := $(ROOT)/build
SIMDIR  := $(BUILD)/sim
FWOUT   := $(BUILD)/fw
VIVDIR  := $(ROOT)/vivado

RTL     := $(ROOT)/rtl/vendor/picorv32.v   \
           $(ROOT)/rtl/vendor/spimemio.v   \
           $(ROOT)/rtl/vendor/simpleuart.v \
           $(ROOT)/rtl/bram.v              \
           $(ROOT)/rtl/flash_cache.v       \
           $(ROOT)/rtl/gpio_in.v           \
           $(ROOT)/rtl/soc.v

SIMSRC  := $(RTL) $(ROOT)/sim/vendor/spiflash.v $(ROOT)/sim/tb_soc.v

# Standalone testbench for the flash cache alone, against a trivial
# behavioural stand-in for spimemio (built into the testbench) -- no soc.v,
# no firmware build.
CACHESRC := $(ROOT)/rtl/flash_cache.v $(ROOT)/sim/tb_flash_cache.v

# Standalone testbench for the switch/button GPIO input block alone -- no
# soc.v, no firmware build.
GPIOSRC := $(ROOT)/rtl/gpio_in.v $(ROOT)/sim/tb_gpio_in.v

.PHONY: all project gui firmware sim simcache simgpio bit mcs program check clean distclean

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

check:
	$(MAKE) -C fw check OBJDIR=$(FWOUT)

# ---- simulation -------------------------------------------------------------

sim:
	$(MAKE) -C fw sim FLASH_OFFSET=$(FLASH_OFFSET) OBJDIR=$(FWOUT)
	@mkdir -p $(SIMDIR)
	cd $(SIMDIR) && $(XVLOG) --nolog $(SIMSRC)
	cd $(SIMDIR) && $(XELAB) --nolog -debug typical tb_soc -s tb_soc_sim
	cd $(SIMDIR) && $(XSIM) tb_soc_sim --nolog --runall \
	    --testplusarg firmware=$(FWOUT)/firmware_sim.hex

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

# ---- hardware ---------------------------------------------------------------

bit: | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log build.log \
	    -source $(ROOT)/scripts/build.tcl

mcs: firmware | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log mcs.log \
	    -source $(ROOT)/scripts/mcs.tcl -tclargs $(FLASH_OFFSET)

program: | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log program.log \
	    -source $(ROOT)/scripts/program.tcl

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
