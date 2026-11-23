# ---- open-source bitstream flow ------------------------------------------------
#
# An alternative to flow/vivado/build.tcl that needs no Vivado at all:
#
#   yosys (synth_xilinx) -> nextpnr-himbaechel (xilinx uarch) -> FASM
#     -> prjxray fasm2frames -> xc7frames2bit -> xc7compress.py -> build/top_oss.bit
#
# The tools are NOT on PATH and not packaged for most distributions (only
# yosys is), so they live in one prefix that OXC7 points at. The layout this
# file expects under $(OXC7), all built from source:
#
#   nextpnr/ + build-nextpnr/  openXC7/nextpnr, configured with
#                              -DARCH=himbaechel -DHIMBAECHEL_UARCH=xilinx
#                              -DHIMBAECHEL_XILINX_DEVICES=xc7a50t
#                              -DHIMBAECHEL_PRJXRAY_DB=$(OXC7)/prjxray-db
#   prjxray-db/                openXC7/prjxray-db
#   prjxray/                   openXC7/prjxray, built (build/tools/xc7frames2bit)
#   venv/                      python venv with prjxray's python deps
#   openFPGALoader/ + build-ofl/  trabucayre/openFPGALoader (JTAG programmer)
#
# The Basys 3's xc7a35t has no chipdb of its own: nextpnr aliases it to the
# xc7a50t die (same silicon), which is why the chipdb file is named
# chipdb-xc7a50t.bin while --device still says xc7a35tcpg236-1 (the package
# pinout comes from prjxray-db/artix7/xc7a35tcpg236-1).
#
# What was verified ON HARDWARE with this flow (Basys 3, Rev D): JTAG load of
# the bitstream, MMCM 100 -> 50 MHz, STARTUPE2 clocking the flash (JEDEC ID
# read back), UART bootloader sync, erase/write/CRC-verify of the app region
# over UART, execute-in-place of an app from flash, and configuration from
# flash.
#
# Compression: xc7frames2bit writes every frame, a fixed 2,191,964 bytes for
# this device -- ~94 KB PAST the 2 MB the flash layout reserves below the app
# region, which a flashed image would overwrite (Vivado's COMPRESS TRUE image
# is far smaller and fit). flow/oss/xc7compress.py therefore rewrites the frame
# transfer with multi-frame writes (all-zero frames, nearly all of them, become
# FAR + MFWR pairs): 1,344,082 bytes in the current two-core build, well below
# the 2 MB app-region boundary at 0x200000.
# The packet shapes were copied from a Vivado-built compressed image of this
# device, and the tool checks its own output against a model of the frame
# pipeline before writing it. Confirmed on hardware: the compressed image
# configures over JTAG and from flash, and an app uploaded afterwards leaves
# the bitstream intact.
#
# What it does NOT do:
#  - No CONFIG_* properties: nextpnr ignores CFGBVS/CONFIG_MODE/CONFIGRATE/
#    COMPRESS from board/basys3/basys3.xdc, so the flash is read in the power-on
#    default (x1) mode, not SPIx4 at 33 MHz. It boots fine, just slower.
#  - No timing sign-off: nextpnr reports its own Fmax estimate (see
#    build/oss/pnr.log) instead of Vivado's WNS/WHS gate in build.tcl.
#    xdc set_false_path lines are ignored too.

OXC7        ?= $(HOME)/prog/openxc7
YOSYS       ?= yosys
OSS_PNR     ?= $(OXC7)/build-nextpnr/nextpnr-himbaechel
OSS_CHIPDB  ?= $(OXC7)/build-nextpnr/himbaechel/uarch/xilinx/chipdb-xc7a50t.bin
OSS_XRAYDB  ?= $(OXC7)/prjxray-db/artix7
OSS_PYTHON  ?= $(OXC7)/venv/bin/python
OSS_F2F     ?= $(OXC7)/prjxray/utils/fasm2frames.py
OSS_F2BIT   ?= $(OXC7)/prjxray/build/tools/xc7frames2bit
OSS_COMPRESS ?= $(ROOT)/flow/oss/xc7compress.py
# nextpnr's placement/router seed. Deterministic per seed; pinned because
# the default (1) produced a 47 MHz routing of this design's long
# t1_ext_addr->decode->arbiter path once the hardware bootloader became
# unconditional (the logic never changed -- the router just scattered the
# hop chain badly), while seed 2 lands it comfortably above the 50 MHz
# target. Change it only with a full Fmax check.
OSS_SEED ?= 2
OFL         ?= $(OXC7)/build-ofl/openFPGALoader
# openFPGALoader loads this small helper bitstream to reach the flash over
# JTAG; it looks for it under /usr/local/share unless "make install"ed, so
# point at the copy in its source tree.
OFL_BRIDGE  ?= $(OXC7)/openFPGALoader/spiOverJtag/spiOverJtag_xc7a35tcpg236.bit.gz

OSS_PART    := xc7a35tcpg236-1
OSSDIR      := $(BUILD)/oss
OSS_BIT     := $(BUILD)/top_oss.bit

# Same source list flow/vivado/build.tcl reads: everything in $(RTL) (sim.mk) plus
# the board top, which sim does not use.
OSS_SRC     := $(RTL) $(ROOT)/board/basys3/top.v

# trampoline.hex (fw/boot/trampoline.S: the trampoline + core 1's stub) is
# the $readmemh image baked into the boot ROM at synthesis, exactly as
# build.tcl's -generic BOOTROM_INIT does. The ISP wire protocol itself is
# rtl/bootfsm.v's -- the flow needs the fw tree only for that one hex.
ROM_HEX := $(FWOUT)/trampoline.hex

$(OSSDIR)/top.json: $(OSS_SRC) $(ROM_HEX) | $(OSSDIR)
	$(YOSYS) -q -l $(OSSDIR)/synth.log -p "\
	    read_verilog -sv $(OSS_SRC); \
	    chparam -set BOOTROM_INIT \"$(ROM_HEX)\" top; \
	    synth_xilinx -flatten -arch xc7 -top top; \
	    write_json $@"

$(OSSDIR)/top.fasm: $(OSSDIR)/top.json $(ROOT)/board/basys3/basys3.xdc
	$(OSS_PNR) --device $(OSS_PART) --chipdb $(OSS_CHIPDB) --seed $(OSS_SEED) \
	    -o xdc=$(ROOT)/board/basys3/basys3.xdc --json $< -o fasm=$@ \
	    --router router2 -l $(OSSDIR)/pnr.log

$(OSSDIR)/top.frames: $(OSSDIR)/top.fasm
	$(OSS_PYTHON) $(OSS_F2F) --part $(OSS_PART) --db-root $(OSS_XRAYDB) $< $@

$(OSSDIR)/top_raw.bit: $(OSSDIR)/top.frames
	$(OSS_F2BIT) --part_file $(OSS_XRAYDB)/$(OSS_PART)/part.yaml \
	    --part_name $(OSS_PART) --frm_file $< --output_file $@

$(OSS_BIT): $(OSSDIR)/top_raw.bit $(OSSDIR)/top.frames $(OSS_COMPRESS)
	python3 $(OSS_COMPRESS) --part-json $(OSS_XRAYDB)/$(OSS_PART)/part.json \
	    --frames $(OSSDIR)/top.frames --in $< --out $@
	@boundary=$$(printf '%d' $(FLASH_OFFSET)); \
	size=$$(stat -c%s $@); \
	if [ $$boundary -le $$size ]; then \
	    echo "E: $@ is $$size bytes, at or past the app-region boundary ($(FLASH_OFFSET))" >&2; \
	    echo "   a flashed image would overwrite the app region -- refusing" >&2; \
	    exit 1; \
	fi

$(OSSDIR):
	mkdir -p $@

# the trampoline ROM image first (fw/boot/trampoline.S): its hex is baked
# into the bitstream. The ISP protocol itself is rtl/bootfsm.v's.
ossbit: trampoline_image
	$(MAKE) $(OSS_BIT)

# Volatile load: configuration memory only, lost at power-off, flash
# untouched. The safe first thing to try on a new board.
ossprogram: ossbit
	$(OFL) -b basys3 $(OSS_BIT)

# Persistent: writes the bitstream to flash and read-back verifies it. The
# size guard on $(OSS_BIT) is what keeps that promise true: the compressed
# image must end below the app region (0x200000), or an app uploaded with
# "make isp" and the bitstream cannot coexist.
ossflash: ossbit
	$(OFL) -b basys3 --bridge $(OFL_BRIDGE) --verify -f $(OSS_BIT)

.PHONY: ossbit ossprogram ossflash
