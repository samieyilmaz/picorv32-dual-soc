# ---- Vivado flow ---------------------------------------------------------------

bit: trampoline_image | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log build.log \
	    -source $(ROOT)/flow/vivado/build.tcl

# Bitstream-only flash image: firmware is the bootloader's job (make isp),
# never JTAG's. Needs only the bitstream, not the firmware build.
mcs: bit | $(BUILD)
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log mcs.log \
	    -source $(ROOT)/flow/vivado/mcs.tcl

program: | $(BUILD)
	@test -s $(BUILD)/top.mcs || { \
	    echo "E: $(BUILD)/top.mcs does not exist -- run 'make mcs' first" >&2; \
	    exit 1; \
	}
	@if [ $(BUILD)/top.mcs -ot $(BUILD)/top.bit ]; then \
	    echo "W: top.mcs is older than top.bit -- it flashes a stale bitstream; consider 'make mcs' first" >&2; \
	fi
	cd $(BUILD) && $(VIVADO) -mode batch -nojournal -log program.log \
	    -source $(ROOT)/flow/vivado/program.tcl

.PHONY: bit mcs program
