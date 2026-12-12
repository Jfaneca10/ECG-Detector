#!/usr/bin/env python3
"""
mutants.py -- TEST DE MUTACIONES del testbench.

IDEA: la cobertura dice que lineas se EJECUTARON, no que el testbench las
COMPRUEBE. Aqui se rompe el RTL a proposito (un "mutante" = un cambio pequeno,
tipo error de diseno realista) y se comprueba que el testbench FALLA. Un mutante
que sobrevive (el TB sigue en PASS) es un agujero de verificacion o un mutante
equivalente (cambio sin efecto observable).

Uso:  python3 mutants.py [filtro]      (filtro = texto en el nombre del mutante)
Salida: tabla con "KILLED por" (scoreboard / SVA / chequeo manual / watchdog).
"""
import os, re, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
RTL  = os.path.join(HERE, "..", "rtl", "ecg_sample_validator.sv")
TBS  = [os.path.join(HERE, "..", "tb", f) for f in
        ("ecg_val_checker.sv", "ecg_val_cov.sv", "ecg_validator_tb.sv")]
MAIN = os.path.join(HERE, "main.cpp")
OUT  = os.path.join(HERE, "build_mut")

# --------------------------------------------------------------------------
# (nombre, descripcion, [(texto_viejo, texto_nuevo), ...])
# Los 4 primeros reponen los defectos de la v1 (original del usuario).
# --------------------------------------------------------------------------
M = []
def mut(name, desc, *pairs): M.append((name, desc, list(pairs)))

# ---- defectos de la v1 ------------------------------------------------------
mut("v1_carrera_cierre", "FIX-1 revertido: el cierre borra los acumuladores del slot que llega a la vez",
    ("      miss_mask <= miss_mask_nxt;          // [FIX-1]\n      cause_acc <= cause_nxt;\n      bad_cnt   <= bad_nxt;\n", ""),
    ("        wbuf[idx] <= slot_data;\n",
     "        wbuf[idx] <= slot_data;\n        miss_mask[idx] <= slot_miss;\n        cause_acc <= cause_acc | slot_cause;\n        if (slot_miss || (slot_cause != '0)) bad_cnt <= bad_cnt + 1'b1;\n"),
    ("        win_cause  <= cause_acc | ((n_miss != '0 && !interp_ok) ? CAUSE_W'(1 << C_GAP) : '0);\n",
     "        win_cause  <= cause_acc | ((n_miss != '0 && !interp_ok) ? CAUSE_W'(1 << C_GAP) : '0);\n        miss_mask <= '0;\n        cause_acc <= '0;\n        bad_cnt   <= '0;\n"))
mut("v1_miss_fault_off_by_one", "FIX-2 revertido: MISS_FAULT exige N+1 huecos",
    ("f_stall = (miss_run_n >= MW'(MISS_FAULT));", "f_stall = (miss_run_n > MW'(MISS_FAULT));"),
    ("(miss_run == MW'(MISS_FAULT)) ? miss_run", "(miss_run == MW'(MISS_FAULT+1)) ? miss_run"),
    ("localparam int MW = $clog2(MISS_FAULT+1);", "localparam int MW = $clog2(MISS_FAULT+2);"))
mut("v1_prev_miss_reset0", "FIX-3 revertido: tras el reset se compara contra una muestra previa inventada (0)",
    ("prev_miss <= 1'b1;                  // [FIX-3] aun no hay muestra previa", "prev_miss <= 1'b0;"))
mut("v1_periodo_miss_p_mas_1", "FIX-7 revertido: slots missing cada P+1 ciclos",
    ("tmr       <= TW'(TIMEOUT - PERIOD_CLKS + 1); // proximo slot en 1 periodo EXACTO [FIX-7]",
     "tmr       <= TW'(TIMEOUT - PERIOD_CLKS);"))

# ---- saturacion --------------------------------------------------------------
mut("sat_hi_gt", "umbral alto: >= pasa a >", ("slot_data >= SAT_HI", "slot_data > SAT_HI"))
mut("sat_lo_lt", "umbral bajo: <= pasa a <", ("slot_data <= SAT_LO", "slot_data < SAT_LO"))
mut("sat_sin_margen", "SAT_MARGIN ignorado en el umbral alto",
    ("DATA_W'( (2**(DATA_W-1)-1) - SAT_MARGIN)", "DATA_W'( (2**(DATA_W-1)-1))"))
mut("sat_no_es_fallo_duro", "la saturacion no lleva a RECOV",
    ("hard_fault = f_sat | f_lo | f_stall;", "hard_fault = f_lo | f_stall;"))
# ---- electrodo suelto --------------------------------------------------------
mut("leadoff_sin_causa", "el lead-off no aparece en win_cause", ("slot_cause[C_LEADOFF] = f_lo;", "slot_cause[C_LEADOFF] = 1'b0;"))
mut("leadoff_no_es_fallo_duro", "el lead-off no lleva a RECOV", ("hard_fault = f_sat | f_lo | f_stall;", "hard_fault = f_sat | f_stall;"))
mut("warmup_sin_recarga_leadoff", "lead-off en calentamiento no recarga la cuenta", ("if (f_lo)            wcnt <= CW'(WARMUP_N);", "if (1'b0)            wcnt <= CW'(WARMUP_N);"))
# ---- spike -------------------------------------------------------------------
mut("spike_ge", "spike: > pasa a >=", ("(absdiff > (DATA_W+1)'(SPIKE_TH))", "(absdiff >= (DATA_W+1)'(SPIKE_TH))"))
mut("spike_sin_abs", "spike: sin valor absoluto (saltos negativos no se detectan)", ("absdiff = diff[DATA_W] ? -diff : diff;", "absdiff = diff;"))
mut("spike_ignora_prev_miss", "spike: se evalua tambien tras un hueco", ("f_spike = !slot_miss && !prev_miss && (absdiff", "f_spike = !slot_miss && (absdiff"))
# ---- flatline ----------------------------------------------------------------
mut("flat_umbral_mas_1", "flat: exige una muestra mas", ("run_n >= RW'(FLAT_N-1)", "run_n >= RW'(FLAT_N)"))
mut("flat_umbral_menos_1", "flat: salta una muestra antes", ("run_n >= RW'(FLAT_N-1)", "run_n >= RW'(FLAT_N-2)"))
mut("flat_no_reinicia_en_hueco", "flat: la racha sobrevive a un hueco",
    ("    same    = !slot_miss && !prev_miss && (slot_data == prev_data);", "    same    = !slot_miss && (slot_data == prev_data);"))
# ---- duplicados / temporizador -----------------------------------------------
mut("dup_sin_marca", "el duplicado no marca C_DUP", ("slot_cause[C_DUP]     = slot_dup;", "slot_cause[C_DUP]     = 1'b0;"))
mut("min_gap_le", "duplicado: < pasa a <=", ("if (tmr < TW'(MIN_GAP)) begin", "if (tmr <= TW'(MIN_GAP)) begin"))
mut("timeout_tarde", "timeout un ciclo tarde", ("end else if (tmr == TW'(TIMEOUT)) begin", "end else if (tmr == TW'(TIMEOUT+1)) begin"))
mut("dup_no_se_consume", "dup_pend no se borra al usarlo", ("          slot_dup  <= dup_pend;          // duplicado pendiente de avisar\n          dup_pend  <= 1'b0;\n",
                                                           "          slot_dup  <= dup_pend;          // duplicado pendiente de avisar\n"))
# ---- FSM ---------------------------------------------------------------------
mut("recov_sin_recarga", "RECOV no se recarga ante un nuevo fallo",
    ("            if (hard_fault)      wcnt <= CW'(RECOV_N);\n            else if (wcnt == '0) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          default",
     "            if (hard_fault)      wcnt <= wcnt;\n            else if (wcnt == '0) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          default"))
mut("warm_flag_solo_en_warmup", "WARMUP solo se marca en el arranque (no en RECOV)", ("f_warm  = (st != ST_RUN);", "f_warm  = (st == ST_WARMUP);"))
mut("stall_umbral_menos_1", "ADC parado: un hueco antes", ("f_stall = (miss_run_n >= MW'(MISS_FAULT));", "f_stall = (miss_run_n >= MW'(MISS_FAULT-1));"))
mut("stall_no_es_fallo_duro", "ADC parado no lleva a RECOV", ("hard_fault = f_sat | f_lo | f_stall;", "hard_fault = f_sat | f_lo;"))
# ---- interpolacion y validez de ventana --------------------------------------
mut("interp_trunca_a_cero", "promedio truncado hacia 0 en vez de -inf", ("idata[i] = DATA_W'(isum >>> 1);", "idata[i] = DATA_W'(isum / 2);"))
mut("interp_vecino_repetido", "interpolacion usa dos veces el vecino izquierdo",
    ("isum     = (DATA_W+1)'(wbuf[i-1]) + (DATA_W+1)'(wbuf[i+1]);", "isum     = (DATA_W+1)'(wbuf[i-1]) + (DATA_W+1)'(wbuf[i-1]);"))
mut("interp_permite_borde_inicial", "se acepta hueco en la posicion 0", ("                && !miss_mask[0] && !miss_mask[WIN_N-1]\n", "                && !miss_mask[WIN_N-1]\n"))
mut("interp_permite_borde_final", "se acepta hueco en la ultima posicion", ("                && !miss_mask[0] && !miss_mask[WIN_N-1]\n", "                && !miss_mask[0]\n"))
mut("interp_permite_consecutivos", "se aceptan huecos consecutivos", ("                && ((miss_mask & (miss_mask >> 1)) == '0);", "                && 1'b1;"))
mut("interp_max_mas_1", "un hueco interpolable de mas", ("n_miss <= BW'(MAX_INTERP))", "n_miss <= BW'(MAX_INTERP+1))"))
mut("valida_ignora_causas", "win_valid ignora cause_acc", ("win_valid  <= (cause_acc == '0) && (n_miss == '0 || interp_ok);", "win_valid  <= (n_miss == '0 || interp_ok);"))
mut("interp_flag_siempre_0", "win_interp nunca se activa", ("win_interp <= (cause_acc == '0) && (n_miss != '0) && interp_ok;", "win_interp <= 1'b0;"))
mut("gap_sin_causa", "ventana descartada por huecos sin C_GAP", ("((n_miss != '0 && !interp_ok) ? CAUSE_W'(1 << C_GAP) : '0)", "'0"))
mut("nbad_solo_huecos", "win_nbad solo cuenta huecos", ("if (slot_miss || (slot_cause != '0)) bad_nxt = bad_nxt + 1'b1;", "if (slot_miss) bad_nxt = bad_nxt + 1'b1;"))
# ---- datos -------------------------------------------------------------------
mut("offset_sin_invertir", "conversion de offset sin invertir el MSB", ("{~adc_data[DATA_W-1], adc_data[DATA_W-2:0]}", "{adc_data[DATA_W-1], adc_data[DATA_W-2:0]}"))
mut("ventana_cierra_antes", "la ventana se cierra con WIN_N-1 slots", ("if (idx == IW'(WIN_N-1)) begin", "if (idx == IW'(WIN_N-2)) begin"))

# ---- mas mutantes (arranque, contadores, equivalentes) ---------------------
mut("miss_leadoff_ignorado", "el lead-off visto en un slot missing se ignora",
    ("        slot_miss <= 1'b1;                // muestra perdida\n        slot_lo   <= adc_leadoff;",
     "        slot_miss <= 1'b1;                // muestra perdida\n        slot_lo   <= 1'b0;"))
mut("tmr_reset_cero", "tmr arranca en 0 tras el reset (la 1.a muestra pronto seria 'duplicado')",
    ("      tmr       <= TW'(MIN_GAP);\n      slot_stb  <= 1'b0;", "      tmr       <= '0;\n      slot_stb  <= 1'b0;"))
mut("warmup_cuenta_de_menos", "el calentamiento acaba un slot antes",
    ("            else if (wcnt == '0) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          ST_RUN:",
     "            else if (wcnt == CW'(1)) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          ST_RUN:"))
mut("recov_sale_antes", "la recuperacion acaba un slot antes",
    ("            else if (wcnt == '0) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          default",
     "            else if (wcnt == CW'(1)) st   <= ST_RUN;\n            else                 wcnt <= wcnt - 1'b1;\n          end\n          default"))
mut("run_flat_sin_saturar", "el contador de repeticiones no satura (da la vuelta)",
    ("else if (same)  run_n = (run == RW'(FLAT_N)) ? run : run + 1'b1;", "else if (same)  run_n = run + 1'b1;"))
mut("miss_run_sin_saturar", "el contador de huecos seguidos no satura (da la vuelta)",
    ("(miss_run == MW'(MISS_FAULT)) ? miss_run : miss_run + 1'b1;", "miss_run + 1'b1;"))
mut("EQUIV_run_en_hueco_a_cero", "(EQUIVALENTE esperado) en un hueco 'run' se pone a 0 en vez de mantenerse",
    ("    if (slot_miss)  run_n = run;", "    if (slot_miss)  run_n = '0;"))

# --------------------------------------------------------------------------
def build_and_run(name, src):
    d = os.path.join(OUT, name)
    os.makedirs(d, exist_ok=True)
    f = os.path.join(d, "rtl.sv")
    open(f, "w").write(src)
    cmd = ["verilator", "--cc", "--exe", "--build", "-j", "2", "--timing", "--assert",
           "--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-WIDTH", "-Wno-DECLFILENAME", "-Wno-UNUSED",
           "-Wno-PINCONNECTEMPTY", "-Wno-UNOPTFLAT", "-Wno-CASEINCOMPLETE", "-Wno-INITIALDLY",
           "-CFLAGS", "-O1", "--top-module", "ecg_validator_tb", "-Mdir", os.path.join(d, "obj"),
           f] + TBS + [MAIN, "-o", "sim"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    exe = os.path.join(d, "obj", "sim")
    if r.returncode != 0 or not os.path.exists(exe):
        return "INVALIDO", "no compila", ""
    try:
        r = subprocess.run([exe, "+verilator+seed+1", "+NRAND=16000"], capture_output=True, text=True, timeout=240)
    except subprocess.TimeoutExpired:
        return "KILLED", "timeout/colgado", ""
    out = r.stdout + r.stderr
    first = ""
    for l in out.splitlines():
        if "[TB][ERR]" in l or "[SVA]" in l and "violada" in l or "FATAL" in l:
            first = l.strip(); break
    if "RESULT: PASS" in out and r.returncode == 0:
        return "SOBREVIVE", "", ""
    how = []
    if re.search(r"\[TB\]\[ERR\].*(ventana #|INESPERADA|no llegaron)", out): how.append("scoreboard")
    if re.search(r"\[TB\]\[ERR\].*(DUT valid|win_data\[|esperado=)", out) and "ventana #" not in out: how.append("chequeo manual")
    if "[SVA]" in out and "violada" in out: how.append("SVA")
    if "FATAL" in out: how.append("preparacion/watchdog")
    if r.returncode != 0 and not how: how.append("abort")
    return "KILLED", "+".join(dict.fromkeys(how)) or "otro", first

def main():
    flt = sys.argv[1] if len(sys.argv) > 1 else ""
    base = open(RTL).read()
    os.makedirs(OUT, exist_ok=True)
    rows = []
    t0 = time.time()
    for name, desc, pairs in M:
        if flt and flt not in name: continue
        src = base
        ok = True
        for old, new in pairs:
            if src.count(old) != 1:
                print(f"[!] {name}: el texto a mutar aparece {src.count(old)} veces: {old[:60]!r}")
                ok = False; break
            src = src.replace(old, new)
        if not ok:
            rows.append((name, "ERROR-SCRIPT", "", desc, "")); continue
        st, how, first = build_and_run(name, src)
        rows.append((name, st, how, desc, first))
        print(f"{name:34s} {st:10s} {how:34s} ({time.time()-t0:5.0f}s)", flush=True)
    k = sum(1 for r in rows if r[1] == "KILLED")
    s = [r for r in rows if r[1] == "SOBREVIVE"]
    i = sum(1 for r in rows if r[1] in ("INVALIDO", "ERROR-SCRIPT"))
    valid = len(rows) - i
    print(f"\nMUTANTES: {valid} validos | {k} muertos | {len(s)} sobreviven | {i} invalidos")
    if valid: print(f"INDICE DE MUTACION: {100.0 * k / valid:.1f} %")
    for r in s: print(f"  SOBREVIVE: {r[0]} -- {r[3]}")
    with open(os.path.join(HERE, "mutants_report.txt"), "w") as fh:
        fh.write("nombre | resultado | detectado_por | descripcion | primer_fallo\n")
        for r in rows: fh.write(" | ".join(r) + "\n")

if __name__ == "__main__":
    main()
