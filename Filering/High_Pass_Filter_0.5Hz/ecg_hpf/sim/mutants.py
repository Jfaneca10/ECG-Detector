#!/usr/bin/env python3
"""
mutants.py -- TEST DE MUTACIONES del testbench del filtro paso alto.

Un "mutante" = un cambio pequeno al RTL, tipo error de diseno realista. Se comprueba que el
testbench FALLA. Un superviviente es un agujero del TB o un mutante EQUIVALENTE (sin efecto
observable; los marcados EQUIV_ se esperan supervivientes y se justifican en el README).

Uso:  python3 mutants.py [filtro] [-jN]      (filtro = texto en el nombre del mutante)
"""
import os, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
RTL  = os.path.join(HERE, "..", "rtl", "ecg_hpf.sv")
TBS  = [os.path.join(HERE, "..", "tb", f) for f in ("ecg_hpf_checker.sv", "ecg_hpf_cov.sv", "ecg_hpf_tb.sv")]
MAIN = os.path.join(HERE, "main.cpp")
OUT  = os.path.join(HERE, "build_mut")

M = []
def mut(name, desc, *pairs): M.append((name, desc, list(pairs)))

# ---- aritmetica ---------------------------------------------------------------------------
mut("b0_mas_1", "coeficiente B0 + 1 LSB", ("opb = CWID'(B0_C); end", "opb = CWID'(B0_C + 1); end"))
mut("d1_menos_1", "coeficiente D1 - 1 LSB", ("opb = CWID'(D1_C); end", "opb = CWID'(D1_C - 1); end"))
mut("e2_mas_1", "coeficiente E2 + 1 LSB", ("opb = CWID'(E2_C); end", "opb = CWID'(E2_C + 1); end"))
mut("d1_e2_intercambiados", "se usan D1 y E2 al reves",
    ("S_M1:    begin opa = y;          opb = CWID'(D1_C); end", "S_M1:    begin opa = y;          opb = CWID'(E2_C); end"),
    ("default: begin opa = y;          opb = CWID'(E2_C); end", "default: begin opa = y;          opb = CWID'(D1_C); end"))
mut("producto_truncado", "el producto D1*y / E2*y se TRUNCA (no se redondea)",
    ("prod_rnd_w = (prod + (PW'(1) <<< (CD-1))) >>> CD;", "prod_rnd_w = prod >>> CD;"))
mut("redondeo_producto_mal", "constante de redondeo del producto = 2^CD en vez de 2^(CD-1)",
    ("(PW'(1) <<< (CD-1))", "(PW'(1) <<< CD)"))
mut("salida_truncada", "la salida se trunca (floor) en vez de redondear",
    ("o_full   = (y + (ZW'(1) <<< (FR-1))) >>> FR;", "o_full   = y >>> FR;"))
mut("redondeo_salida_mal", "constante de redondeo de la salida = 2^(FR-2)",
    ("o_full   = (y + (ZW'(1) <<< (FR-1))) >>> FR;", "o_full   = (y + (ZW'(1) <<< (FR-2))) >>> FR;"))
mut("z1_sin_doble", "z1' = z1 + z2 - t1 (falta el factor 2)", ("z1 <= (z1 <<< 1) + z2 - t1;", "z1 <= z1 + z2 - t1;"))
mut("z1_signo_t1", "z1' = 2 z1 + z2 + t1", ("z1 <= (z1 <<< 1) + z2 - t1;", "z1 <= (z1 <<< 1) + z2 + t1;"))
mut("z2_signo_t2", "z2' = -t2 - z1", ("z2 <= t2 - z1;", "z2 <= -t2 - z1;"))
mut("z2_mas_z1", "z2' = t2 + z1", ("z2 <= t2 - z1;", "z2 <= t2 + z1;"))
mut("y_con_z2", "y = p + z2", ("y  <= p + z1;", "y  <= p + z2;"))
mut("zw_estrecho", "estado con 2 bits menos de cabeza (desborda en el peor caso)",
    ("localparam int ZW    = DATA_W + 3 + FR;", "localparam int ZW    = DATA_W + 1 + FR;"))
# ---- prime ----------------------------------------------------------------------------------
mut("prime_signo", "prime: z1 = +p", ("z1 <= -p;  z2 <= p;  y <= '0;", "z1 <= p;   z2 <= p;  y <= '0;"))
mut("prime_sin_y0", "prime sin forzar y = 0", ("z1 <= -p;  z2 <= p;  y <= '0;", "z1 <= -p;  z2 <= p;  y <= p + z1;"))
mut("prime_en_todas", "prime en TODAS las muestras de la ventana", ("if (prime_q && (idx == '0)) begin", "if (prime_q) begin"))
mut("prime_nunca_tras_hueco", "no se re-inicializa tras un hueco largo",
    ("prime_q  <= win_valid && (!primed || (gap_cnt >= GW'(REPRIME_WIN)));", "prime_q  <= win_valid && !primed;"))
mut("prime_antes_de_tiempo", "se re-inicializa un hueco antes (REPRIME_WIN-1)",
    ("prime_q  <= win_valid && (!primed || (gap_cnt >= GW'(REPRIME_WIN)));", "prime_q  <= win_valid && (!primed || (gap_cnt >= GW'(REPRIME_WIN - 1)));"))
# ---- puente / huecos ------------------------------------------------------------------------
mut("puente_con_ceros", "el puente alimenta ceros en vez de x_last", ("x_sel = (mode_q == M_BRIDGE) ? x_last : win_data[idx];", "x_sel = (mode_q == M_BRIDGE) ? '0 : win_data[idx];"))
mut("puente_nunca", "nunca hay puente (todo hueco congela el estado)",
    ("? M_BRIDGE : M_SKIP;", "? M_SKIP : M_SKIP;"))
mut("puente_un_hueco_menos", "el puente cubre un hueco menos",
    ("(gap_cnt < GW'(REPRIME_WIN - 1))) ? M_BRIDGE", "(gap_cnt < GW'(REPRIME_WIN - 2))) ? M_BRIDGE"))
mut("puente_un_hueco_mas", "el puente cubre un hueco mas (no cambia NINGUNA salida: ese estado se descarta al re-inicializar; solo lo ve la asercion de politica a_mode_policy)",
    ("(gap_cnt < GW'(REPRIME_WIN - 1))) ? M_BRIDGE", "(gap_cnt < GW'(REPRIME_WIN))) ? M_BRIDGE"))
mut("xlast_siempre", "x_last se actualiza tambien con ventanas invalidas",
    ("          corrupt  <= 1'b0;\n          clip_acc <= 1'b0;\n          idx      <= '0;", "          corrupt  <= 1'b0;\n          clip_acc <= 1'b0;\n          x_last   <= win_data[WIN_N-1];\n          idx      <= '0;"))
mut("xlast_primera", "x_last = primera muestra de la ventana", ("x_last  <= win_data[WIN_N-1];", "x_last  <= win_data[0];"))
mut("gap_no_se_pone_a_cero", "el contador de invalidas no se borra con una valida",
    ("            gap_cnt <= '0;\n            x_last", "            x_last"))
mut("gap_sin_saturar", "el contador de invalidas no satura", ("end else if (gap_cnt != GW'(REPRIME_WIN)) begin", "end else begin"))
mut("valid_q_siempre", "toda ventana se trata como valida", ("valid_q  <= win_valid;", "valid_q  <= 1'b1;"))
mut("invalida_actualiza_estado", "en modo SKIP el estado se actualiza igualmente", ("if (mode_q != M_SKIP) begin\n            z1 <=", "if (1'b1) begin\n            z1 <="))
mut("invalida_escribe_datos", "las ventanas invalidas sobreescriben flt_data", ("if (mode_q == M_REAL) begin\n            flt_data[idx] <= o_sat;", "if (1'b1) begin\n            flt_data[idx] <= o_sat;"))
# ---- saturacion -----------------------------------------------------------------------------
mut("clip_hi_ge", "saturacion alta: > pasa a >=", ("clip_hi  = (o_full > ZW'(OUT_MAX));", "clip_hi  = (o_full >= ZW'(OUT_MAX));"))
mut("clip_lo_le", "saturacion baja: < pasa a <=", ("clip_lo  = (o_full < ZW'(OUT_MIN));", "clip_lo  = (o_full <= ZW'(OUT_MIN));"))
mut("clip_flag_sin_lo", "el flag de saturacion ignora el lado bajo", ("clip_now = clip_hi | clip_lo;", "clip_now = clip_hi;"))
mut("sin_saturacion", "la salida envuelve en vez de saturar", ("o_sat    = clip_hi ? OUT_MAX : clip_lo ? OUT_MIN : OUT_W'(o_full);", "o_sat    = OUT_W'(o_full);"))
mut("sat_max_menos_1", "satura a OUT_MAX-1", ("o_sat    = clip_hi ? OUT_MAX :", "o_sat    = clip_hi ? OUT_MAX - 1'b1 :"))
mut("clip_acc_no_se_borra", "clip_acc no se borra al aceptar una ventana", ("          corrupt  <= 1'b0;\n          clip_acc <= 1'b0;", "          corrupt  <= 1'b0;"))
mut("clip_flag_sin_cualificar", "flt_clip no se cualifica con valid/corrupt", ("flt_clip   <= valid_q && !corrupt && clip_acc;", "flt_clip   <= clip_acc;"))
mut("primed_flag_sin_cualificar", "flt_primed no se cualifica con valid/corrupt", ("flt_primed <= valid_q && !corrupt && prime_q;", "flt_primed <= prime_q;"))
# ---- overrun / control ------------------------------------------------------------------------
mut("overrun_sin_pulso", "el overrun no genera flt_overrun", ("        flt_overrun <= 1'b1;\n        corrupt     <= 1'b1;", "        corrupt     <= 1'b1;"))
mut("overrun_no_corrompe", "el overrun no marca la ventana como corrupta", ("        flt_overrun <= 1'b1;\n        corrupt     <= 1'b1;", "        flt_overrun <= 1'b1;"))
mut("overrun_solo_hasta_U", "el overrun en el ultimo estado U no corrompe (si corrompe: win_data ya cambio)", ("        corrupt     <= 1'b1;", "        if (st != S_U) corrupt <= 1'b1;"))
mut("corrupto_sin_invalidar", "una ventana corrupta sale con flt_valid", ("flt_valid  <= valid_q && !corrupt;", "flt_valid  <= valid_q;"))
mut("corrupto_no_reprime", "tras una ventana corrupta el estado no se invalida", ("          if (corrupt) primed <= 1'b0;            // estado dudoso: re-inicializar\n", ""))
mut("corrupt_no_se_borra", "corrupt no se borra al aceptar", ("          corrupt  <= 1'b0;\n          clip_acc <= 1'b0;", "          clip_acc <= 1'b0;"))
mut("una_muestra_menos", "se procesan WIN_N-1 muestras", ("if (idx == IW'(WIN_N - 1)) st <= S_DONE;", "if (idx == IW'(WIN_N - 2)) st <= S_DONE;"))
# ---- reset ------------------------------------------------------------------------------------
mut("reset_sin_primed", "primed no se reinicia con el reset", ("      primed <= 1'b0; gap_cnt <= '0;", "      gap_cnt <= '0;"))
mut("EQUIV_reset_sin_z", "(EQUIVALENTE esperado) z1/z2 no se reinician: tras el reset primed=0 y el prime los sobrescribe",
    ("      z1 <= '0; z2 <= '0; p <= '0;", "      p <= '0;"))
mut("EQUIV_reset_sin_gap", "(EQUIVALENTE esperado) gap_cnt no se reinicia: con primed=0 no se usa y la 1.a valida lo borra",
    ("      primed <= 1'b0; gap_cnt <= '0;", "      primed <= 1'b0;"))

# --------------------------------------------------------------------------------------------
def build_and_run(name, src):
    d = os.path.join(OUT, name)
    os.makedirs(d, exist_ok=True)
    f = os.path.join(d, "rtl.sv")
    open(f, "w").write(src)
    cmd = ["verilator", "--cc", "--exe", "--build", "-j", "2", "--timing", "--assert",
           "--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-WIDTH", "-Wno-DECLFILENAME", "-Wno-UNUSED",
           "-Wno-PINCONNECTEMPTY", "-Wno-UNOPTFLAT", "-Wno-CASEINCOMPLETE", "-Wno-INITIALDLY", "-Wno-MULTIDRIVEN",
           "-CFLAGS", "-O1", "--top-module", "ecg_hpf_tb", "-Mdir", os.path.join(d, "obj"),
           f] + TBS + [MAIN, "-o", "sim"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    exe = os.path.join(d, "obj", "sim")
    if r.returncode != 0 or not os.path.exists(exe):
        return "INVALIDO", "no compila", (r.stderr or r.stdout)[-300:].replace("\n", " ")
    try:
        r = subprocess.run([exe, "+verilator+seed+1", "+NRAND=3000", "+FAILFAST"], capture_output=True, text=True, timeout=300)
    except subprocess.TimeoutExpired:
        return "KILLED", "timeout/colgado", ""
    out = r.stdout + r.stderr
    first = ""
    for l in out.splitlines():
        if "[TB][ERR]" in l or ("[SVA]" in l and "violada" in l) or "FATAL" in l:
            first = l.strip(); break
    if "RESULT: PASS" in out and r.returncode == 0:
        return "SOBREVIVE", "", ""
    how = []
    if re.search(r"\[TB\]\[ERR\].*(salida=|flt_valid=|flt_primed=|flt_clip=|espuria)", out): how.append("scoreboard")
    if re.search(r"\[TB\]\[ERR\].*(a mano|pulsos flt_overrun|respuesta en frecuencia|coeficientes)", out): how.append("chequeo manual")
    if "[SVA]" in out and "violada" in out: how.append("SVA")
    if "FATAL" in out or "watchdog" in out: how.append("watchdog")
    if r.returncode != 0 and not how: how.append("abort")
    return "KILLED", "+".join(dict.fromkeys(how)) or "otro", first

def run_one(item):
    name, desc, pairs = item
    base = open(RTL).read()
    src = base
    for old, new in pairs:
        if src.count(old) != 1:
            return (name, "ERROR-SCRIPT", "", desc, f"el texto aparece {src.count(old)} veces: {old[:60]!r}")
        src = src.replace(old, new)
    st, how, first = build_and_run(name, src)
    return (name, st, how, desc, first)

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("-j")]
    jobs = next((int(a[2:]) for a in sys.argv[1:] if a.startswith("-j")), 3)
    flt = args[0] if args else ""
    os.makedirs(OUT, exist_ok=True)
    items = [m for m in M if flt in m[0]]
    t0 = time.time(); rows = []
    with ThreadPoolExecutor(max_workers=jobs) as ex:
        for r in ex.map(run_one, items):
            rows.append(r)
            print(f"{r[0]:32s} {r[1]:10s} {r[2]:30s} ({time.time()-t0:5.0f}s)", flush=True)
    k = sum(1 for r in rows if r[1] == "KILLED")
    s = [r for r in rows if r[1] == "SOBREVIVE"]
    i = sum(1 for r in rows if r[1] in ("INVALIDO", "ERROR-SCRIPT"))
    valid = len(rows) - i
    print(f"\nMUTANTES: {valid} validos | {k} muertos | {len(s)} sobreviven | {i} invalidos")
    if valid: print(f"INDICE DE MUTACION: {100.0 * k / valid:.1f} %")
    for r in s: print(f"  SOBREVIVE: {r[0]} -- {r[3]}")
    for r in rows:
        if r[1] in ("INVALIDO", "ERROR-SCRIPT"): print(f"  {r[1]}: {r[0]} -- {r[4]}")
    with open(os.path.join(HERE, "mutants_report.txt"), "w") as fh:
        fh.write("nombre | resultado | detectado_por | descripcion | primer_fallo\n")
        for r in rows: fh.write(" | ".join(r) + "\n")

if __name__ == "__main__":
    main()
