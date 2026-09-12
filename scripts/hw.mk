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

.PHONY: bit mcs program isp