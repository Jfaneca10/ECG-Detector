# ============================================================================
# Makefile (Verilator 5.x) -- validador de muestras ECG
#   make run         regresion completa, config RAPIDA (periodo 24 ciclos)
#   make smoke       config con los parametros REALES (periodo 40000, calentamiento 750...)
#   make cov         run + smoke + informe de cobertura (codigo + funcional)
#   make run RTL=../orig/ecg_sample_validator.sv DEFS=+define+ORIG_RTL    (RTL original)
#   make waves       como run pero con +define+WAVES -> waves.vcd (gtkwave)
#   make lint        lint -Wall del RTL
# ============================================================================
VERILATOR ?= verilator
RTL       ?= ../rtl/ecg_sample_validator.sv
DEFS      ?=
SEED      ?= 1
NRAND     ?= 40000
BUILD     ?= build
TBSRC      = ../tb/ecg_val_checker.sv ../tb/ecg_val_cov.sv ../tb/ecg_validator_tb.sv
MAIN       = $(abspath main.cpp)

# configuracion rapida (por defecto del TB) y configuracion "real"
GEN_FAST  =
GEN_REAL  = -GPERIOD_CLKS=40000 -GWARMUP_N=750 -GRECOV_N=125 -GFLAT_N=50 -GSMOKE=1

VFLAGS = --cc --exe --build --timing --assert --coverage --timescale 1ns/1ps \
         -Wno-fatal -Wno-WIDTH -Wno-DECLFILENAME -Wno-UNUSED -Wno-PINCONNECTEMPTY \
         -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-INITIALDLY \
         -j 2 -CFLAGS -O1 --top-module ecg_validator_tb $(DEFS)

define build
	$(VERILATOR) $(VFLAGS) $(2) -Mdir $(BUILD)/$(1) $(RTL) $(TBSRC) $(MAIN) -o sim_$(1) \
	  > $(BUILD)/$(1).log 2>&1 || (cat $(BUILD)/$(1).log; exit 1)
endef

.PHONY: run smoke cov waves lint clean
run:
	@mkdir -p $(BUILD)
	$(call build,fast,$(GEN_FAST))
	./$(BUILD)/fast/sim_fast +verilator+seed+$(SEED) +NRAND=$(NRAND) +cov=$(BUILD)/fast.dat | tee $(BUILD)/fast.out
	@grep -q "RESULT: PASS" $(BUILD)/fast.out

smoke:
	@mkdir -p $(BUILD)
	$(call build,real,$(GEN_REAL))
	./$(BUILD)/real/sim_real +verilator+seed+$(SEED) +cov=$(BUILD)/real.dat | tee $(BUILD)/real.out
	@grep -q "RESULT: PASS" $(BUILD)/real.out

cov: run smoke
	python3 covsum.py $(RTL) $(BUILD)/fast.dat $(BUILD)/real.dat $(BUILD)/fast.out $(BUILD)/real.out

waves:
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) --trace -CFLAGS -DWAVES +define+WAVES -Mdir $(BUILD)/waves $(RTL) $(TBSRC) $(MAIN) -o sim_waves > $(BUILD)/waves.log 2>&1 || (cat $(BUILD)/waves.log; exit 1)
	./$(BUILD)/waves/sim_waves +verilator+seed+$(SEED) +TEST=t13

lint:
	$(VERILATOR) --lint-only -Wall --timescale 1ns/1ps -Wno-DECLFILENAME --top-module ecg_sample_validator $(RTL)

clean:
	rm -rf $(BUILD) *.dat waves.vcd
