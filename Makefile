PYTHON  ?= python3
PYTEST  ?= pytest
SIM     ?= icarus
ASSERT  ?= 1

RTL_CORE := rtl/sram_dp.v rtl/skid_buf.v rtl/clk_gate.v rtl/pe.v rtl/array.v \
            rtl/epilogue_tables.v rtl/requant.v rtl/buffers.v rtl/controller.v \
            rtl/top.v rtl/gemm_sequencer.v rtl/gemm_top.v rtl/mbist.v \
            rtl/rst_sync.v rtl/cdc_sync.v rtl/axi_lite_csr.v \
            rtl/axi_mem_adapter.v rtl/soc_top.v

.PHONY: help lint sim sim-icarus sim-verilator synth equiv csr drv openlane-4x4 clean

help:
	@echo "Targets: lint, sim, sim-icarus, sim-verilator, synth, equiv, csr, drv, openlane-4x4, clean"

lint:
	iverilog -g2001 -Wall -o /dev/null $(RTL_CORE)
	verilator --lint-only -Wall --top-module soc_top -Irtl $(RTL_CORE)

sim:
	SIM=$(SIM) ASSERT_ON=$(ASSERT) $(PYTEST) tb/ -v

sim-icarus:
	SIM=icarus ASSERT_ON=$(ASSERT) $(PYTEST) tb/ -v

sim-verilator:
	SIM=verilator ASSERT_ON=$(ASSERT) $(PYTEST) tb/ -v

synth:
	$(PYTHON) synth/run_synth.py --targets requant top_4x4

equiv:
	$(PYTHON) synth/equiv_check.py

csr:
	$(PYTHON) tools/gen_csr.py

drv:
	gcc -Wall -Wextra -c sw/systolic_drv.c -o /tmp/systolic_drv.o
	$(PYTHON) sw/compile_gemm.py

openlane-4x4:
	docker run --rm -it \
		-v "$(CURDIR)":/work -w /work \
		-v "$(HOME)/.volare":/root/.volare \
		ghcr.io/efabless/openlane2:2.3.10 \
		openlane openlane/config_4x4.json

clean:
	rm -rf tb/sim_build* sim_build* .pytest_cache __pycache__ */__pycache__
	rm -f *.vcd *.fst *.vvp results.xml
