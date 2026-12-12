# ============================================================================
# Makefile (Verilator 5.x) -- filtro paso alto ECG (bloque 2)
#   make run      regresion completa (config por defecto: DATA_W=12, WIN_N=12, OUT_W=12)
#   make cfg2     otra configuracion (WIN_N=8, OUT_W=13, REPRIME_WIN=2, FR=12, CD=18): el TB es parametrico
#   make cov      run + informe de cobertura (codigo + funcional)
#   make waves    volcado VCD de un solo test (+TEST=t07)
#   make lint     lint -Wall del RTL
# ============================================================================
VERILATOR ?= verilator
RTL       ?= ../rtl/ecg_hpf.sv
DEFS      ?=
SEED      ?= 1
NRAND     ?= 6000
BUILD     ?= build
TBSRC      = ../tb/ecg_hpf_checker.sv ../tb/ecg_hpf_cov.sv ../tb/ecg_hpf_tb.sv
MAIN       = $(abspath main.cpp)
GEN_CFG2   = -GWIN_N=8 -GOUT_W=13 -GREPRIME_WIN=2 -GFR=12 -GCD=18 -GB0_C=4060 -GD1_C=4659 -GE2_C=4618 -GTOL_LSB=0.7

VFLAGS = --cc --exe --build --timing --assert --coverage --timescale 1ns/1ps \
         -Wno-fatal -Wno-WIDTH -Wno-DECLFILENAME -Wno-UNUSED -Wno-PINCONNECTEMPTY \
         -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-INITIALDLY -Wno-MULTIDRIVEN \
         -j 2 -CFLAGS -O1 --top-module ecg_hpf_tb $(DEFS)

define build
	$(VERILATOR) $(VFLAGS) $(2) -Mdir $(BUILD)/$(1) $(RTL) $(TBSRC) $(MAIN) -o sim_$(1) \
	  > $(BUILD)/$(1).log 2>&1 || (cat $(BUILD)/$(1).log; exit 1)
endef

.PHONY: run cfg2 cov waves lint clean
run:
	@mkdir -p $(BUILD)
	$(call build,main,)
	./$(BUILD)/main/sim_main +verilator+seed+$(SEED) +NRAND=$(NRAND) +cov=$(BUILD)/main.dat | tee $(BUILD)/main.out
	@grep -q "RESULT: PASS" $(BUILD)/main.out

cfg2:
	@mkdir -p $(BUILD)
	$(call build,cfg2,$(GEN_CFG2))
	./$(BUILD)/cfg2/sim_cfg2 +verilator+seed+$(SEED) +NRAND=$(NRAND) +cov=$(BUILD)/cfg2.dat | tee $(BUILD)/cfg2.out
	@grep -q "RESULT: PASS" $(BUILD)/cfg2.out

cov: run
	python3 covsum.py $(RTL) $(BUILD)/main.dat $(BUILD)/main.out

waves:
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) --trace -CFLAGS -DWAVES +define+WAVES -Mdir $(BUILD)/waves $(RTL) $(TBSRC) $(MAIN) -o sim_waves > $(BUILD)/waves.log 2>&1 || (cat $(BUILD)/waves.log; exit 1)
	./$(BUILD)/waves/sim_waves +verilator+seed+$(SEED) +TEST=t07

lint:
	$(VERILATOR) --lint-only -Wall --timescale 1ns/1ps -Wno-DECLFILENAME --top-module ecg_hpf $(RTL)

clean:
	rm -rf $(BUILD) *.dat waves.vcd
