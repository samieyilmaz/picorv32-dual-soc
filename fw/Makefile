# Firmware build for the PicoRV32 boot-to-BRAM SoC.
#
# Sources are split CMSIS-style so any number of programs share one platform:
#
#   device/core/          core_picorv32.h -- the CPU: custom IRQ ops, mask, timer
#   device/picorv_soc/    the SoC: device header, startup, vector table,
#                         SystemInit, linker script
#   drivers/              peripheral drivers
#   apps/<name>/          programs; every *.c in the directory is linked in
#
# Device and driver objects are compiled once, into $(OBJDIR)/lib, and linked
# into every program. Every directory under apps/ is discovered automatically
# and built as $(OBJDIR)/<name>.elf: adding a program is just "create
# apps/<name>/" -- no Makefile line needed.
#
# $(OBJDIR)/firmware.elf, the image "make mcs" packs into flash, is a copy of
# whichever app APP= names (default "blink"): "make APP=switches" picks it.
#
# All output goes to $(OBJDIR) so this directory holds only source. The top-level
# Makefile passes OBJDIR=<root>/build/fw; the default here keeps a standalone
# "make -C fw" landing in the same place.

TOOLCHAIN ?= $(HOME)/prog/xilinx/2026.1/gnu/riscv/lin/bin
CROSS     ?= $(TOOLCHAIN)/riscv64-unknown-elf-

CC      = $(CROSS)gcc
OBJCOPY = $(CROSS)objcopy
OBJDUMP = $(CROSS)objdump
NM      = $(CROSS)nm
SIZE    = $(CROSS)size

OBJDIR ?= $(CURDIR)/../build/fw

# Physical flash offset the payload is programmed to -- the top-level Makefile
# passes this through; the ?= default below only matters for a standalone
# "make -C fw". check-flash below cross-checks this against scripts/mcs.tcl,
# rtl/soc.v's FLASH_PHYS_BASE and the linker script's FLASH origin.
FLASH_OFFSET ?= 0x200000

DEVICE   = device/picorv_soc
LDSCRIPT = $(DEVICE)/linker/picorv_soc.ld
INC      = -Idevice/core -I$(DEVICE)/include -Idrivers

# Plain RV32I: no M, no C, and no _zicsr -- picorv32 has no standard CSRs.
ARCH    = -march=rv32i -mabi=ilp32

# -MMD -MP: per-object header dependencies, pulled in by -include at the end.
CFLAGS  = $(ARCH) -Os -ffreestanding -fno-builtin -std=c11 \
          -Wall -Wextra -msmall-data-limit=0 \
          -ffunction-sections -fdata-sections $(INC) -MMD -MP

ASFLAGS = $(ARCH) $(INC) -MMD -MP

# -nostdlib drops libgcc too, so -lgcc goes back on the end: without it any
# '*', '/' or '%' in C fails to link with undefined __mulsi3 / __udivsi3.
LDFLAGS = $(ARCH) -nostdlib -Wl,-T,$(LDSCRIPT) -Wl,--gc-sections \
          -Wl,--no-warn-rwx-segments
LIBS    = -lgcc

# Simulation build: the real 20 ms tick and the 115200 baud divisor need tens
# of millions of cycles to show anything, so shrink both for xsim; 2000
# cycles per tick keeps several LED transitions inside a short run. Only
# program objects see these: TICK_CYCLES belongs to the app, and UART_DIV_VAL
# is consumed by the inline uart_init() in drivers/uart.h, so the shared lib
# objects need no sim variant.
SIM_DEFS = -DTICK_CYCLES=2000u -DUART_DIV_VAL=4u

# Shared platform, linked as plain objects -- NOT a .a archive: the CPU
# reaches _irq_stub by address, never by symbol, so an archive would
# silently leave out the object that holds it, KEEP() or not.
LIB_SRCS = $(DEVICE)/source/startup_picorv_soc.S \
           $(DEVICE)/source/irq_picorv_soc.c \
           $(DEVICE)/source/system_picorv_soc.c \
           drivers/uart.c
LIB_OBJS = $(patsubst %,$(OBJDIR)/lib/%.o,$(basename $(LIB_SRCS)))

# Which app APP= selects becomes firmware.elf; passed as APP=$(APP) by the
# top-level Makefile's "firmware" recipe too.
APP ?= blink

# Every apps/<name>/ directory becomes a program named after it. A plain
# variable, assigned here (ahead of "all", whose prerequisite list is
# expanded immediately) rather than down by the PROGRAM calls, which merely
# define the rules that build each $(OBJDIR)/<name>.elf -- definition order
# does not matter for those, only for this expansion.
APPS := $(notdir $(wildcard apps/*))

# "all" must stay the first rule in this file: the top-level Makefile's
# "firmware" target runs "$(MAKE) -C fw" with no explicit goal, relying on
# make's default-goal-is-the-first-rule behaviour.
all: $(OBJDIR)/firmware.bin $(OBJDIR)/firmware.hex $(OBJDIR)/firmware.dis check-irq check-flash check-map \
     $(foreach a,$(APPS),$(OBJDIR)/$(a).elf) bootloader

# firmware_sim.bin is named explicitly (not just firmware_sim.hex, which
# depends on it) so make does not treat it as a throwaway intermediate of
# the %.elf -> %.bin -> %.hex chain and delete it after the build: the top
# Makefile's "simisp" target stats it directly.
sim: $(OBJDIR)/firmware_sim.bin $(OBJDIR)/firmware_sim.hex $(OBJDIR)/firmware_sim.dis

$(OBJDIR)/lib/%.o: %.c
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -c -o $@ $<

$(OBJDIR)/lib/%.o: %.S
	@mkdir -p $(@D)
	$(CC) $(ASFLAGS) -c -o $@ $<

# A program: $(1) = output name, $(2) = app directory, $(3) = extra CFLAGS.
# Its objects go to $(OBJDIR)/$(1)/, so two builds of the same app (hardware
# and sim) never share an object file.
define PROGRAM
$(1)_OBJS := $$(patsubst $(2)/%.c,$$(OBJDIR)/$(1)/%.o,$$(wildcard $(2)/*.c))
PROGRAM_OBJS += $$($(1)_OBJS)

$$(OBJDIR)/$(1)/%.o: $(2)/%.c
	@mkdir -p $$(@D)
	$$(CC) $$(CFLAGS) $(3) -c -o $$@ $$<

$$(OBJDIR)/$(1).elf: $$(LIB_OBJS) $$($(1)_OBJS) $$(LDSCRIPT)
	$$(CC) $$(LDFLAGS) -Wl,-Map,$$(OBJDIR)/$(1).map -o $$@ \
	      $$(LIB_OBJS) $$($(1)_OBJS) $$(LIBS)
	@$$(SIZE) $$@
endef

$(foreach a,$(APPS),$(eval $(call PROGRAM,$(a),apps/$(a),)))

# Simulation image for "make sim" at the top level: always blink, regardless
# of APP -- the testbench regression is written against it.
$(eval $(call PROGRAM,firmware_sim,apps/blink,$(SIM_DEFS)))

# Hardware image, packed into the flash by "make mcs" at the top level: a
# copy of $(OBJDIR)/$(APP).elf, so .bin/.hex/.dis and check-irq below only
# redo work when the selected image actually changed. Only add the real
# prerequisite when apps/$(APP)/ exists, so an invalid APP fails with the
# clear message in the recipe below instead of make's generic "no rule".
ifneq ($(wildcard apps/$(APP)),)
$(OBJDIR)/firmware.elf: $(OBJDIR)/$(APP).elf
endif

$(OBJDIR)/firmware.elf: FORCE
	@test -d apps/$(APP) || { \
	    echo "error: APP=$(APP) -- no apps/$(APP)/ directory (available: $(APPS))" >&2; \
	    exit 1; \
	}
	@mkdir -p $(@D)
	@cmp -s $(OBJDIR)/$(APP).elf $@ || cp $(OBJDIR)/$(APP).elf $@

FORCE:

# ---- bootloader (fw/boot/) --------------------------------------------------
#
# Outside apps/ on purpose (see fw/boot/bootloader.ld), so it is not picked
# up by $(APPS) and does not share LIB_OBJS/LDSCRIPT with the app build: it
# has its own linker script (a separate 8K ROM / 4K RAM layout) and links
# only its own sources plus drivers/uart.c -- never device/picorv_soc's
# startup/IRQ/system objects, which target the app's PROGADDR_RESET/.boot
# placement and would be meaningless (or, for .boot, orphan-section noise)
# here.
BOOT_SRCS     = boot/startup_boot.S boot/flash_spi.c boot/boot.c drivers/uart.c
BOOT_LDSCRIPT = boot/bootloader.ld
BOOT_LDFLAGS  = $(ARCH) -nostdlib -Wl,-T,$(BOOT_LDSCRIPT) -Wl,--gc-sections \
                -Wl,--no-warn-rwx-segments

# A bootloader build: $(1) = output name, $(2) = extra CFLAGS (the sim
# build's shorter wait / faster UART / shorter frame timeout). Objects go
# to $(OBJDIR)/$(1)/, same as PROGRAM above, so the hardware and sim builds
# never share an object file.
define BOOTLOADER
$(1)_OBJS := $$(foreach s,$$(BOOT_SRCS),$$(OBJDIR)/$(1)/$$(notdir $$(basename $$(s))).o)
BOOTLOADER_OBJS += $$($(1)_OBJS)

$$(OBJDIR)/$(1)/%.o: boot/%.c Makefile
	@mkdir -p $$(@D)
	$$(CC) $$(CFLAGS) $(2) -c -o $$@ $$<

$$(OBJDIR)/$(1)/%.o: boot/%.S Makefile
	@mkdir -p $$(@D)
	$$(CC) $$(ASFLAGS) -c -o $$@ $$<

$$(OBJDIR)/$(1)/%.o: drivers/%.c Makefile
	@mkdir -p $$(@D)
	$$(CC) $$(CFLAGS) $(2) -c -o $$@ $$<

$$(OBJDIR)/$(1).elf: $$($(1)_OBJS) $(BOOT_LDSCRIPT)
	$$(CC) $$(BOOT_LDFLAGS) -Wl,-Map,$$(OBJDIR)/$(1).map -o $$@ \
	      $$($(1)_OBJS) $$(LIBS)
	@$$(SIZE) $$@
endef

# FLASH_PHYS_BASE goes into every bootloader build (hardware and sim alike,
# unlike UART_DIV_VAL/BOOT_WAIT_CYCLES/FRAME_IDLE_CYCLES below, which differ
# between them) so fw/boot/boot.c's FLASH_PHYS_BASE comes from this Makefile's
# FLASH_OFFSET instead of being restated as a literal in the source -- see the
# #ifndef fallback in boot.c for a standalone "make -C fw" with no -D at all.
BOOT_DEFS = -DFLASH_PHYS_BASE=$(FLASH_OFFSET)u

# Hardware build: 1 Mbaud, 50 MHz / (48 + 2) -- NOT uart.h's 115200 default.
# scripts/isp.py opens the port at 1000000, so without this flag the board
# listens at the wrong rate and never syncs (and simulation cannot catch it:
# bootloader_sim sets its own divider below).
$(eval $(call BOOTLOADER,bootloader,$(BOOT_DEFS) -DUART_DIV_VAL=48u))
# Sim build: short wait window and frame-idle timeout, but the hardware's
# real 1 Mbaud divider -- NOT the app sim build's UART_DIV_VAL=4. At 4 a byte
# lasts 60 clocks, while the receive loop in fw/boot/boot.c spends ~55-90
# picorv32 cycles per byte, so simpleuart's 1-byte buffer overruns: the test
# would fail at a rate the board never runs. 48 gives the same 500-clock byte
# period, and so the same margin, as the hardware.
$(eval $(call BOOTLOADER,bootloader_sim,$(BOOT_DEFS) -DUART_DIV_VAL=48u -DBOOT_WAIT_CYCLES=50000u -DFRAME_IDLE_CYCLES=20000u))

# bootloader.bin/_sim.bin are named explicitly below (not left as bare
# prerequisites of their .hex), for the same intermediate-file reason as
# firmware_sim.bin above.
bootloader:     $(OBJDIR)/bootloader.elf     $(OBJDIR)/bootloader.bin     $(OBJDIR)/bootloader.hex     $(OBJDIR)/bootloader.dis
bootloader_sim: $(OBJDIR)/bootloader_sim.elf $(OBJDIR)/bootloader_sim.bin $(OBJDIR)/bootloader_sim.hex $(OBJDIR)/bootloader_sim.dis

$(OBJDIR)/%.bin: $(OBJDIR)/%.elf
	$(OBJCOPY) -O binary $< $@

# Byte-addressed hex for sim/vendor/spiflash.v, placed at the physical flash
# offset the model will be asked to read from.
$(OBJDIR)/%.hex: $(OBJDIR)/%.bin bin2hex.py
	python3 bin2hex.py $< $@ $(FLASH_OFFSET)

# The boot ROM is a plain 32-bit-wide $readmemh array (rtl/bootrom.v), not
# spiflash.v's byte-addressed model: no @offset, one word per line, padded
# to the ROM's full 2048 words. These explicit rules take precedence over
# the byte-mode pattern rule just above for these two files specifically.
$(OBJDIR)/bootloader.hex: $(OBJDIR)/bootloader.bin bin2hex.py
	python3 bin2hex.py --words $< $@

$(OBJDIR)/bootloader_sim.hex: $(OBJDIR)/bootloader_sim.bin bin2hex.py
	python3 bin2hex.py --words $< $@

$(OBJDIR)/%.dis: $(OBJDIR)/%.elf
	$(OBJDUMP) -d -S $< > $@

# Sanity report used by verification step 1.
check: $(OBJDIR)/firmware.elf
	@echo "--- symbols ---"
	@$(NM) -n $< | grep -E 'Reset_Handler|_sdata|_edata|_sbss|_ebss|_data_load_start|_stack_top|\bmain\b|_irq_stub|__VECTOR_TABLE|_sivt|_eivt|_eitcm|_ivt_load_start|_irq_stack_top'
	@echo "--- sections ---"
	@$(OBJDUMP) -h $< | grep -E 'Idx|\.boot|\.text|\.rodata|\.data|\.bss|\.isr_vector|\.itcm'

# Hard sync check against the RTL and against each other: the one silent
# failure mode in this design is firmware moving while the bitstream keeps
# jumping to the old address. Since the bootloader landed, RESET no longer
# goes to the app directly, so this now checks three links instead of two:
#   - rtl/soc.v PROGADDR_IRQ    == firmware.elf's   _irq_stub    (unchanged)
#   - rtl/soc.v PROGADDR_RESET  == bootloader.elf's  _start       (the CPU's
#     actual reset vector now points at the boot ROM, not the app)
#   - picorv_soc.h APP_ENTRY_ADDR == firmware.elf's Reset_Handler (the
#     bootloader's own jump target after 'G' / an unsynced timeout, so this
#     link no longer runs through the RTL at all)
check-irq: $(OBJDIR)/firmware.elf $(OBJDIR)/bootloader.elf
	@fw_irq=$$($(NM) $(OBJDIR)/firmware.elf   | awk '/ _irq_stub$$/     {print "0x"$$1}'); \
	 fw_rst=$$($(NM) $(OBJDIR)/firmware.elf   | awk '/ Reset_Handler$$/ {print "0x"$$1}'); \
	 boot_rst=$$($(NM) $(OBJDIR)/bootloader.elf | awk '/ _start$$/      {print "0x"$$1}'); \
	 rtl_irq=$$(grep -oP 'localparam \[31:0\] PROGADDR_IRQ_L\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _); \
	 rtl_rst=$$(grep -oP 'localparam \[31:0\] PROGADDR_RESET_L\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _); \
	 hdr_flash=$$(grep -oP '#define FLASH_BASE\s+\K0x[0-9a-fA-F]+' device/picorv_soc/include/picorv_soc.h); \
	 app_entry_off=$$(grep -oP '#define APP_ENTRY_ADDR\s+\(FLASH_BASE \+ \K0x[0-9a-fA-F]+' device/picorv_soc/include/picorv_soc.h); \
	 test -n "$$hdr_flash"    || { echo "check-irq: FLASH_BASE not found in picorv_soc.h"; exit 1; }; \
	 test -n "$$app_entry_off" || { echo "check-irq: APP_ENTRY_ADDR not found (or no longer FLASH_BASE + const) in picorv_soc.h"; exit 1; }; \
	 app_entry=$$(printf '0x%x' $$(($$hdr_flash + $$app_entry_off))); \
	 test -n "$$fw_irq"   || { echo "check-irq: _irq_stub not found"; exit 1; }; \
	 test -n "$$fw_rst"   || { echo "check-irq: Reset_Handler not found"; exit 1; }; \
	 test -n "$$boot_rst" || { echo "check-irq: bootloader.elf _start not found"; exit 1; }; \
	 test -n "$$app_entry" || { echo "check-irq: APP_ENTRY_ADDR not found in picorv_soc.h"; exit 1; }; \
	 test $$(($$fw_irq)) -eq $$((0x$$rtl_irq)) || { echo "PROGADDR_IRQ mismatch: fw _irq_stub $$fw_irq vs rtl 0x$$rtl_irq"; exit 1; }; \
	 test $$(($$boot_rst)) -eq $$((0x$$rtl_rst)) || { echo "PROGADDR_RESET mismatch: bootloader _start $$boot_rst vs rtl 0x$$rtl_rst"; exit 1; }; \
	 test $$(($$fw_rst)) -eq $$(($$app_entry)) || { echo "APP_ENTRY_ADDR mismatch: fw Reset_Handler $$fw_rst vs picorv_soc.h $$app_entry"; exit 1; }; \
	 echo "check-irq: PROGADDR_IRQ=0x$$rtl_irq matches _irq_stub; PROGADDR_RESET=0x$$rtl_rst matches bootloader _start; APP_ENTRY_ADDR=$$app_entry matches Reset_Handler"

# Hard sync check for the +2MB flash bias (see the file header comment in
# rtl/soc.v and the README's flash-window discussion): the same physical
# offset is restated in five places purely because Vivado's non-project flow,
# the top-level Makefile, this Makefile, and fw/boot/boot.c each need their
# own copy, with only this target -- not prose -- keeping them from drifting
# apart. Lives here rather than the top-level Makefile because, like
# check-irq just above, every value it reads (rtl/soc.v, scripts/mcs.tcl, the
# linker script) is most naturally reached with fw/ as the working directory,
# and it belongs in the same firmware-build gate as check-irq.
#   - top Makefile's FLASH_OFFSET     == fw/Makefile's FLASH_OFFSET
#   - fw/Makefile's FLASH_OFFSET      == rtl/soc.v's FLASH_PHYS_BASE default
#   - fw/Makefile's FLASH_OFFSET      == scripts/mcs.tcl's default offset
#   - rtl/soc.v's FLASH_BASE localparam (the CPU-side window base) ==
#     the linker script's FLASH region ORIGIN
check-flash:
	@top_off=$$(grep -oP '^FLASH_OFFSET\s*\?=\s*\K\S+' ../Makefile); \
	 fw_off=$$(grep -oP '^FLASH_OFFSET\s*\?=\s*\K\S+' Makefile); \
	 rtl_bias=$$(grep -oP 'FLASH_PHYS_BASE\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _); \
	 mcs_off=$$(grep -oP 'set offset\s+\K0x[0-9a-fA-F]+' ../scripts/mcs.tcl); \
	 rtl_base=$$(grep -oP 'localparam \[31:0\] FLASH_BASE\s*=\s*32.h\K[0-9a-fA-F_]+' ../rtl/soc.v | tr -d _); \
	 ld_origin=$$(grep -oP 'FLASH\s*\(rx\)\s*:\s*ORIGIN\s*=\s*\K0x[0-9a-fA-F]+' device/picorv_soc/linker/picorv_soc.ld); \
	 test -n "$$top_off"   || { echo "check-flash: FLASH_OFFSET not found in ../Makefile"; exit 1; }; \
	 test -n "$$fw_off"    || { echo "check-flash: FLASH_OFFSET not found in fw/Makefile"; exit 1; }; \
	 test -n "$$rtl_bias"  || { echo "check-flash: FLASH_PHYS_BASE not found in ../rtl/soc.v"; exit 1; }; \
	 test -n "$$mcs_off"   || { echo "check-flash: offset not found in ../scripts/mcs.tcl"; exit 1; }; \
	 test -n "$$rtl_base"  || { echo "check-flash: FLASH_BASE not found in ../rtl/soc.v"; exit 1; }; \
	 test -n "$$ld_origin" || { echo "check-flash: FLASH region ORIGIN not found in the linker script"; exit 1; }; \
	 test $$(($$top_off))    -eq $$(($$fw_off))    || { echo "check-flash: FLASH_OFFSET mismatch: top-level Makefile $$top_off vs fw/Makefile $$fw_off"; exit 1; }; \
	 test $$(($$fw_off))     -eq $$((0x$$rtl_bias)) || { echo "check-flash: FLASH_OFFSET mismatch: fw/Makefile $$fw_off vs rtl/soc.v FLASH_PHYS_BASE 0x$$rtl_bias"; exit 1; }; \
	 test $$(($$fw_off))     -eq $$(($$mcs_off))    || { echo "check-flash: FLASH_OFFSET mismatch: fw/Makefile $$fw_off vs scripts/mcs.tcl offset $$mcs_off"; exit 1; }; \
	 test $$((0x$$rtl_base)) -eq $$(($$ld_origin))  || { echo "check-flash: flash window base mismatch: rtl/soc.v FLASH_BASE 0x$$rtl_base vs linker FLASH origin $$ld_origin"; exit 1; }; \
	 echo "check-flash: FLASH_OFFSET=$$fw_off agrees across the top-level Makefile, fw/Makefile, rtl/soc.v's FLASH_PHYS_BASE, and scripts/mcs.tcl; rtl/soc.v's FLASH_BASE=0x$$rtl_base matches the linker script's FLASH origin $$ld_origin"

# Hard sync check for the peripheral map: every base in picorv_soc.h is a
# hand-copy of a localparam in rtl/soc.v, and until this target existed
# nothing verified the two agreed -- check-irq and check-flash cover only the
# reset/IRQ vectors and the flash bias, so moving a peripheral was the one
# map edit that could pass the whole build silently and only show up as a
# peripheral that reads zero on hardware.
#
# rtl/soc.v is the authority (its own header comment says the localparams
# win), so the direction is one-way: grep each base out of the RTL, emit a
# _Static_assert against the header's macro, and let the compiler decide.
# That way the header may keep writing its bases as expressions
# (PERIPH_BASE + 0x...) -- the C preprocessor evaluates them, no arithmetic
# is reimplemented here -- while the RTL side stays plain 32'h literals for
# the grep to read.
#
# Pairs are <rtl/soc.v localparam>:<picorv_soc.h macro>; the names differ
# where the RTL names a decode signal and the header names a peripheral.
MAP_PAIRS = FLASH_BASE:FLASH_BASE BOOTROM_BASE:BOOTROM_BASE BRAM_BASE:BRAM_BASE \
            UART_BASE:UART_BASE LED_BASE:GPIO_BASE SW_BASE:SWITCH_BASE \
            BTN_BASE:BUTTON_BASE SPICFG_BASE:SPIMEM_BASE \
            BUSFAULT_BASE:BUSFAULT_BASE

check-map:
	@mkdir -p $(OBJDIR); out=$(OBJDIR)/check_map.c; \
	 echo '#include "picorv_soc.h"' > $$out; \
	 for pair in $(MAP_PAIRS); do \
	   rtl=$${pair%%:*}; hdr=$${pair##*:}; \
	   v=$$(grep -oP "localparam \[31:0\] $$rtl\s*=\s*32'h\K[0-9a-fA-F_]+" ../rtl/soc.v | tr -d _); \
	   test -n "$$v" || { echo "check-map: localparam $$rtl not found in ../rtl/soc.v"; exit 1; }; \
	   echo "_Static_assert($$hdr == 0x$${v}u, \"$$hdr in picorv_soc.h != $$rtl in rtl/soc.v\");" >> $$out; \
	 done; \
	 $(CC) $(filter-out -MMD -MP,$(CFLAGS)) -fsyntax-only $$out || { echo "check-map: picorv_soc.h disagrees with rtl/soc.v's decode table (see above)"; exit 1; }; \
	 echo "check-map: picorv_soc.h matches rtl/soc.v for $(words $(MAP_PAIRS)) region/peripheral bases"

clean:
	rm -rf $(OBJDIR)

-include $(LIB_OBJS:.o=.d) $(PROGRAM_OBJS:.o=.d) $(BOOTLOADER_OBJS:.o=.d)

.PHONY: all sim clean check check-irq check-flash check-map FORCE bootloader bootloader_sim
