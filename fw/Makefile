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

# Physical flash offset the payload is programmed to (must match scripts/mcs.tcl
# and the +2MB bias in rtl/soc.v).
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
all: $(OBJDIR)/firmware.bin $(OBJDIR)/firmware.hex $(OBJDIR)/firmware.dis check-irq \
     $(foreach a,$(APPS),$(OBJDIR)/$(a).elf)
sim: $(OBJDIR)/firmware_sim.hex $(OBJDIR)/firmware_sim.dis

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

$(OBJDIR)/%.bin: $(OBJDIR)/%.elf
	$(OBJCOPY) -O binary $< $@

# Byte-addressed hex for sim/vendor/spiflash.v, placed at the physical flash
# offset the model will be asked to read from.
$(OBJDIR)/%.hex: $(OBJDIR)/%.bin bin2hex.py
	python3 bin2hex.py $< $@ $(FLASH_OFFSET)

$(OBJDIR)/%.dis: $(OBJDIR)/%.elf
	$(OBJDUMP) -d -S $< > $@

# Sanity report used by verification step 1.
check: $(OBJDIR)/firmware.elf
	@echo "--- symbols ---"
	@$(NM) -n $< | grep -E 'Reset_Handler|_sdata|_edata|_sbss|_ebss|_data_load_start|_stack_top|\bmain\b|_irq_stub|__VECTOR_TABLE|_sivt|_eivt|_eitcm|_ivt_load_start|_irq_stack_top'
	@echo "--- sections ---"
	@$(OBJDUMP) -h $< | grep -E 'Idx|\.boot|\.text|\.rodata|\.data|\.bss|\.isr_vector|\.itcm'

# Hard sync check against the RTL: the one silent failure mode in this design
# is firmware moving while the bitstream keeps jumping to the old address, so
# grep both PROGADDR parameters out of rtl/soc.v and compare against the
# link addresses of _irq_stub (== PROGADDR_IRQ) and Reset_Handler
# (== PROGADDR_RESET).
check-irq: $(OBJDIR)/firmware.elf
	@fw_irq=$$($(NM) $< | awk '/ _irq_stub$$/     {print "0x"$$1}'); \
	 fw_rst=$$($(NM) $< | awk '/ Reset_Handler$$/ {print "0x"$$1}'); \
	 rtl_irq=$$(grep -oP 'PROGADDR_IRQ\s*\(32.h\K[0-9a-f_]+' ../rtl/soc.v | tr -d _); \
	 rtl_rst=$$(grep -oP 'PROGADDR_RESET\s*\(32.h\K[0-9a-f_]+' ../rtl/soc.v | tr -d _); \
	 test -n "$$fw_irq" || { echo "check-irq: _irq_stub not found"; exit 1; }; \
	 test -n "$$fw_rst" || { echo "check-irq: Reset_Handler not found"; exit 1; }; \
	 test $$(($$fw_irq)) -eq $$((0x$$rtl_irq)) || { echo "PROGADDR_IRQ mismatch: fw $$fw_irq vs rtl 0x$$rtl_irq"; exit 1; }; \
	 test $$(($$fw_rst)) -eq $$((0x$$rtl_rst)) || { echo "PROGADDR_RESET mismatch: fw $$fw_rst vs rtl 0x$$rtl_rst"; exit 1; }; \
	 echo "check-irq: PROGADDR_IRQ=0x$$rtl_irq PROGADDR_RESET=0x$$rtl_rst match firmware"

clean:
	rm -rf $(OBJDIR)

-include $(LIB_OBJS:.o=.d) $(PROGRAM_OBJS:.o=.d)

.PHONY: all sim clean check check-irq FORCE
