# ---- Vivado flow ---------------------------------------------------------------

bit: bootloader | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log build.log \
	    -source $(ROOT)/flow/vivado/build.tcl

# Bitstream-only flash image: firmware is the bootloader's job (make isp),
# never JTAG's. Needs only the bitstream, not the firmware build.
mcs: bit | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log mcs.log \
	    -source $(ROOT)/flow/vivado/mcs.tcl

program: | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log program.log \
	    -source $(ROOT)/flow/vivado/program.tcl

.PHONY: bit mcs program
