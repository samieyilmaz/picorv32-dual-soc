# ---- UART in-system programming -------------------------------------------------

# Reprogram just the app region over UART, without touching the bitstream.
# Press btnC (or PROG) when prompted so the bootloader's 2 s window opens.
isp: firmware
	python3 $(ROOT)/tools/isp.py --port $(PORT) $(FWOUT)/$(APP).bin

# Erase the 2 MB app region over UART and stop: no upload, no 'G'. The
# board stays a programmer and the bitstream is untouched -- unlike
# ispwipe, a later PROG/power-cycle still boots into the programmer.
ispclear:
	python3 $(ROOT)/tools/isp.py --port $(PORT) --erase-app

# Erase the ENTIRE 4 MB flash chip over UART ('F', protocol v2): app AND
# bitstream. Destructive -- after a PROG/power-cycle the board boots
# nothing until JTAG restores it (make bit mcs program). The programmer
# itself keeps running until then, so an app can be re-uploaded with
# `make isp` without ever touching JTAG.
ispwipe:
	python3 $(ROOT)/tools/isp.py --port $(PORT) --erase-chip

.PHONY: isp ispclear ispwipe
