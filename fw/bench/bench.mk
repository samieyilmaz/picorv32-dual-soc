# ---- CoreMark and Dhrystone ------------------------------------------------------
#
# make simbench   build every combination and run it on the simulated SoC; the
#                 clock counts are the hardware's, but the runs are far shorter
#                 than CoreMark's rules ask for (10 s), so not reportable scores
# make bench BENCH_CPU=... BENCH=...   an image for the board, build/bench/
#                 BENCH_CPU=picorv32 (one core) or picorv32x2 (both),
#                 BENCH=coremark or dhrystone; upload it with tools/isp.py
BENCH_DIR  := $(BUILD)/bench
BENCH_CPU  ?= picorv32
BENCH      ?= coremark
BENCH_MEM  ?= flash
BENCH_OPT  ?= O2
BENCH_ITER ?= $(if $(filter coremark,$(BENCH)),0,500000)
BENCH_SIM_OPTS ?= O2 O3

bench:
	$(ROOT)/fw/bench/build.sh $(BENCH_CPU) $(BENCH) $(BENCH_MEM) $(BENCH_OPT) $(BENCH_ITER) $(BENCH_DIR)

simbench:
	$(FW_CONFIGURE)
	$(FW_BUILD) trampoline_image
	@mkdir -p $(SIMDIR)
	$(VERILATOR) --binary --timing -j 4 -O3 -Wno-fatal -Wno-lint -Wno-style --top-module tb_bench \
	    -GBOOTROM_INIT=\"$(FWOUT)/trampoline.hex\" --Mdir $(SIMDIR)/tb_bench_vl -o tb_bench \
	    $(RTL) $(ROOT)/sim/flash/spiflash_rw.v $(ROOT)/sim/soc/tb_bench.v > $(SIMDIR)/tb_bench.log 2>&1
	$(ROOT)/fw/bench/simrun.sh $(SIMDIR) $(BENCH_SIM_OPTS)

.PHONY: bench simbench
