# ---- firmware ----------------------------------------------------------------

# The RISC-V firmware build lives in fw/ as a CMake project. The reusable
# platform -- CMakeLists.txt, picorv-sdk-toolchain.cmake, picorv-sdk.cmake --
# lives together in fw/sdk/; these rules configure the whole tree into
# $(FWOUT) and then drive it with cmake --build, so every image (elf/bin/hex/
# dis) lands in $(FWOUT) exactly where the sim, mcs and isp flows expect it.
FW_CONFIGURE = cmake -S $(ROOT)/fw -B $(FWOUT) \
    -DCMAKE_TOOLCHAIN_FILE=$(ROOT)/fw/sdk/picorv-sdk-toolchain.cmake \
    -DAPP=$(APP) -DFLASH_OFFSET=$(FLASH_OFFSET)
FW_BUILD     = cmake --build $(FWOUT) --target

firmware:
	$(FW_CONFIGURE)
	$(FW_BUILD) firmware

# The UART ISP bootloader that runs at every reset, baked into the bitstream
# as the boot ROM's initial content (rtl/bootrom.v, BOOTROM_INIT).
bootloader:
	$(FW_CONFIGURE)
	$(FW_BUILD) bootloader

check:
	$(FW_CONFIGURE)
	$(FW_BUILD) check

.PHONY: firmware bootloader check