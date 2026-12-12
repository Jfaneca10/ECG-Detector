#!/usr/bin/env python3
"""
covsum.py -- resumen de COBERTURA DE CODIGO (Verilator) solo del RTL del DUT.

Uso: python3 covsum.py <rtl.sv> <run1.dat> [run2.dat ...] [--list]

Verilator instrumenta tres tipos de punto de cobertura:
  line   : cada bloque de codigo se ejecuto al menos una vez
  branch : cada rama de if/else/case/?: se tomo al menos una vez
  toggle : cada bit de cada senal cambio de valor al menos una vez
Varios .dat (varias configuraciones/semillas) se FUSIONAN sumando contadores.

Las EXCLUSIONES (cov_exclusions.txt) son puntos que no se pueden cubrir por
construccion; cada una lleva su justificacion. Una exclusion sin justificacion
no es una exclusion, es esconder un agujero.
"""
import collections, os, re, sys

def load(files):
    pts = {}
    for fn in files:
        for l in open(fn, "rb").read().decode("latin1").splitlines():
            m = re.match(r"C '(.*)' (\d+)$", l)
            if not m: continue
            kv = dict(p.split("\x02", 1) for p in m.group(1).split("\x01") if "\x02" in p)
            key = (kv.get("page", ""), kv.get("f", ""), kv.get("l", ""), kv.get("n", ""), kv.get("o", ""), kv.get("h", ""))
            pts[key] = pts.get(key, 0) + int(m.group(2))
    return pts

def load_excl(path, rtl_path):
    """Una exclusion puede usar @LINE(texto): se sustituye por el numero de la primera
    linea del RTL que contiene `texto` (asi no se rompe al editar el RTL)."""
    ex = []
    rtl_lines = open(rtl_path).read().splitlines() if os.path.exists(rtl_path) else []
    def line_of(txt):
        for i, l in enumerate(rtl_lines, 1):
            if txt in l: return str(i)
        return "-1"
    if os.path.exists(path):
        for l in open(path):
            l = l.strip()
            if not l or l.startswith("#"): continue
            typ, pat, why = [x.strip() for x in l.split("|", 2)]
            pat = re.sub(r"@LINE\((.*?)\)", lambda m: line_of(m.group(1)), pat)
            ex.append((typ, re.compile(pat), why))
    return ex

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    show_list = "--list" in sys.argv
    rtl = os.path.basename(args[0])
    pts = load([a for a in args[1:] if a.endswith(".dat")])
    fouts = [a for a in args[1:] if a.endswith(".out")]
    here = os.path.dirname(os.path.abspath(__file__))
    excl = load_excl(os.path.join(here, "cov_exclusions.txt"), args[0])

    stats = collections.OrderedDict((t, [0, 0, 0]) for t in ("line", "branch", "toggle", "user"))  # cubiertos, total, excluidos
    miss = collections.defaultdict(list)
    used = collections.Counter()
    for (page, f, l, n, o, h), c in sorted(pts.items(), key=lambda kv: (kv[0][0], int(kv[0][2] or 0), kv[0][4])):
        if os.path.basename(f) != rtl and not (page.startswith("v_user") and rtl in page):
            if not (page.startswith("v_user") and "checker" in f): continue
        typ = page.split("/")[0].replace("v_", "")
        if typ not in stats: continue
        if typ == "user": continue            # cover property: se informan aparte
        desc = f"{os.path.basename(f)}:{l} [{o}]"
        excluded = None
        for (et, rx, why) in excl:
            if et == typ and rx.search(desc):
                excluded = (rx.pattern, why); break
        if excluded:
            stats[typ][2] += 1; used[excluded[0]] += 1
            continue
        stats[typ][1] += 1
        if c > 0: stats[typ][0] += 1
        else:     miss[typ].append(desc)

    # cover property (aserciones del checker)
    cp = [(o, c) for (page, f, l, n, o, h), c in pts.items() if page.startswith("v_user")]

    print("\n================ COBERTURA DE CODIGO (solo", rtl, ") ================")
    tot_c = tot_t = 0
    for t, (c, tt, ex) in stats.items():
        if t == "user": continue
        pct = 100.0 * c / tt if tt else 100.0
        extra = f"  (+{ex} excluidos con justificacion)" if ex else ""
        print(f"  {t:7s} {c:5d} / {tt:5d}  = {pct:6.2f} %{extra}")
        tot_c += c; tot_t += tt
    print(f"  {'TOTAL':7s} {tot_c:5d} / {tot_t:5d}  = {100.0 * tot_c / tot_t:6.2f} %")
    if cp:
        print(f"  cover property del checker: {sum(1 for o, c in cp if c > 0)} / {len(cp)} alcanzadas")
    for t in ("line", "branch", "toggle"):
        if miss[t] and (show_list or t != "toggle" or len(miss[t]) <= 40):
            print(f"\n  Puntos de {t} SIN cubrir ({len(miss[t])}):")
            for d in miss[t]: print("    -", d)
    # ---- cobertura funcional (bins del monitor ecg_val_cov), fusionada entre ejecuciones
    if fouts:
        fb = collections.OrderedDict()
        for fn in fouts:
            for l in open(fn, errors="replace"):
                m = re.match(r"COVBIN (\d+) (.+)$", l.strip())
                if m: fb[m.group(2)] = fb.get(m.group(2), 0) + int(m.group(1))
        cats = collections.OrderedDict()
        for n, c in fb.items():
            k = n.split(".")[0]
            cats.setdefault(k, [0, 0]); cats[k][1] += 1; cats[k][0] += (c > 0)
        h = sum(v[0] for v in cats.values()); t = sum(v[1] for v in cats.values())
        print("\n================ COBERTURA FUNCIONAL (bins del monitor, fusionada) ================")
        for k, (c, tt) in cats.items(): print(f"  {k:8s} {c:3d} / {tt:3d}")
        print(f"  {'TOTAL':8s} {h:3d} / {t:3d}  = {100.0 * h / t:6.2f} %")
        for n, c in fb.items():
            if c == 0: print("    SIN cubrir:", n)

    unused = [rx.pattern for (et, rx, why) in excl if used[rx.pattern] == 0]
    if unused: print("\n  [aviso] exclusiones que no casan con ningun punto:", unused)
    if excl:
        print("\n  Exclusiones aplicadas:")
        for (et, rx, why) in excl:
            if used[rx.pattern]: print(f"    [{et}] {rx.pattern}: {why}  ({used[rx.pattern]} puntos)")

if __name__ == "__main__":
    main()
