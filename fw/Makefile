# Firmware build for the PicoRV32 boot-to-BRAM SoC.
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

# Plain RV32I: no M, no C, and no _zicsr -- picorv32 has no standard CSRs.
ARCH    = -march=rv32i -mabi=ilp32

CFLAGS  = $(ARCH) -Os -ffreestanding -fno-builtin -std=c11 \
          -Wall -Wextra -msmall-data-limit=0 \
          -ffunction-sections -fdata-sections

ASFLAGS = $(ARCH)

# -nostdlib drops libgcc too, so -lgcc goes back on the end: without it any
# '*', '/' or '%' in C fails to link with undefined __mulsi3 / __udivsi3.
LDFLAGS = $(ARCH) -nostdlib -Wl,-T,link.ld -Wl,--gc-sections \
          -Wl,-Map,$(OBJDIR)/firmware.map -Wl,--no-warn-rwx-segments
LIBS    = -lgcc

# Simulation build: the real blink delay and 115200 baud divisor need tens of
# millions of cycles to show anything, so shrink both for xsim.
SIM_DEFS = -DDELAY_COUNT=8u -DUART_DIV_VAL=4u

all: $(OBJDIR)/firmware.bin $(OBJDIR)/firmware.hex $(OBJDIR)/firmware.dis
sim: $(OBJDIR)/firmware_sim.hex $(OBJDIR)/firmware_sim.dis

$(OBJDIR):
	mkdir -p $(OBJDIR)

$(OBJDIR)/boot.o: boot.S | $(OBJDIR)
	$(CC) $(ASFLAGS) -c -o $@ $<

$(OBJDIR)/main.o: main.c soc.h | $(OBJDIR)
	$(CC) $(CFLAGS) -c -o $@ $<

$(OBJDIR)/main_sim.o: main.c soc.h | $(OBJDIR)
	$(CC) $(CFLAGS) $(SIM_DEFS) -c -o $@ $<

$(OBJDIR)/firmware.elf: $(OBJDIR)/boot.o $(OBJDIR)/main.o link.ld
	$(CC) $(LDFLAGS) -o $@ $(OBJDIR)/boot.o $(OBJDIR)/main.o $(LIBS)
	@$(SIZE) $@

$(OBJDIR)/firmware_sim.elf: $(OBJDIR)/boot.o $(OBJDIR)/main_sim.o link.ld
	$(CC) $(ARCH) -nostdlib -Wl,-T,link.ld -Wl,--gc-sections \
	      -Wl,--no-warn-rwx-segments -o $@ $(OBJDIR)/boot.o $(OBJDIR)/main_sim.o $(LIBS)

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
	@$(NM) -n $< | grep -E '_start|_sdata|_edata|_sbss|_ebss|_data_load_start|_stack_top|\bmain\b'
	@echo "--- sections ---"
	@$(OBJDUMP) -h $< | grep -E 'Idx|\.boot|\.text|\.rodata|\.data|\.bss'

clean:
	rm -rf $(OBJDIR)

.PHONY: all sim clean check
