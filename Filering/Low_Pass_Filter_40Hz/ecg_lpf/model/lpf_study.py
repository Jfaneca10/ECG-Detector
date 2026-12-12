#!/usr/bin/env python3
"""
lpf_study.py -- estudio del paso bajo de 40 Hz (fs = 250 Hz) para el bloque 3.
  1) compara opciones (Butterworth 2.o/4.o orden, FIR de fase lineal) con numeros;
  2) modelo bit-exacto del biquad elegido (forma transpuesta, ganancia DC EXACTAMENTE 1);
  3) elige FR (bits fraccionarios del estado) y coeficientes enteros.
Uso: python3 lpf_study.py
"""
import math, cmath
import numpy as np

FS, FC = 250.0, 40.0
Q = 1 / math.sqrt(2)

# ----------------------------------------------------------------------------- coeficientes
def butter2(fc=FC, fs=FS):
    K = math.tan(math.pi * fc / fs); D = 1 + K / Q + K * K
    b0 = K * K / D
    return dict(b=(b0, 2 * b0, b0), a=(1.0, 2 * (K * K - 1) / D, (1 - K / Q + K * K) / D))

def freqz(b, a, f, fs=FS):
    z = np.exp(-1j * 2 * np.pi * np.asarray(f) / fs)
    num = sum(bk * z ** k for k, bk in enumerate(b)); den = sum(ak * z ** k for k, ak in enumerate(a))
    return num / den

def gd_samples(b, a, f, fs=FS):                      # retardo de grupo (muestras), derivada numerica de la fase
    df = 0.01
    p = np.unwrap(np.angle(freqz(b, a, np.array([f - df, f + df]))))
    return -(p[1] - p[0]) / (2 * math.pi * 2 * df / fs)

def butter4_sections(fc=FC, fs=FS):                  # 2 biquads con Q = 0.5412 y 1.3066
    K = math.tan(math.pi * fc / fs); out = []
    for q in (0.5411961, 1.3065630):
        D = 1 + K / q + K * K; b0 = K * K / D
        out.append(((b0, 2 * b0, b0), (1.0, 2 * (K * K - 1) / D, (1 - K / q + K * K) / D)))
    return out

def fir_hamming(n=31, fc=FC, fs=FS):
    m = np.arange(n) - (n - 1) / 2
    h = np.sinc(2 * fc / fs * m) * 2 * fc / fs * np.hamming(n)
    return h / h.sum()

def compare():
    c = butter2(); b2, a2 = c['b'], c['a']
    s4 = butter4_sections(); fir = fir_hamming(31)
    f = np.array([1, 5, 10, 20, 25, 40, 50, 60, 100.0])
    H2 = np.abs(freqz(b2, a2, f))
    H4 = np.abs(freqz(*s4[0], f)) * np.abs(freqz(*s4[1], f))
    HF = np.abs(freqz(fir, [1.0], f))
    db = lambda x: 20 * np.log10(np.maximum(x, 1e-9))
    print("f (Hz)           " + "".join("%8.0f" % x for x in f))
    print("Butter 2.o  (dB) " + "".join("%8.1f" % x for x in db(H2)))
    print("Butter 4.o  (dB) " + "".join("%8.1f" % x for x in db(H4)))
    print("FIR 31 tap  (dB) " + "".join("%8.1f" % x for x in db(HF)))
    g2 = [gd_samples(b2, a2, x) for x in (1, 5, 10, 20)]
    g4 = [gd_samples(*s4[0], x) + gd_samples(*s4[1], x) for x in (1, 5, 10, 20)]
    print("retardo grupo (muestras) a 1/5/10/20 Hz:  Butter2 %s   Butter4 %s   FIR %.0f (constante)" %
          (["%.2f" % v for v in g2], ["%.2f" % v for v in g4], 15))
    # efecto sobre un QRS sintetico (gaussiana sigma 10..20 ms, pico 1000): perdida de amplitud de pico
    t = np.arange(-60, 61) / FS
    print("perdida del pico de un QRS (sigma 8 / 12 / 20 ms):")
    for name, fn in (("Butter 2.o", lambda x: lfilt(b2, a2, x)),
                     ("Butter 4.o", lambda x: lfilt(*s4[1], lfilt(*s4[0], x))),
                     ("FIR 31 tap", lambda x: np.convolve(x, fir)[:len(x)])):
        r = []
        for sg in (0.008, 0.012, 0.020):
            x = 1000 * np.exp(-0.5 * (t / sg) ** 2); y = fn(x); r.append(100 * (1 - y.max() / 1000))
        print("   %-11s %s %%" % (name, "  ".join("%5.1f" % v for v in r)))
    print("coste por muestra: Butter2 = 3 mult + 2 estados | Butter4 = 6 mult + 4 estados | FIR31 = 16 mult (simetrico) + 30 muestras de historia")

def lfilt(b, a, x):
    z1 = z2 = 0.0; y = np.zeros(len(x))
    for i, v in enumerate(x):
        y[i] = b[0] * v + z1
        z1 = b[1] * v - a[1] * y[i] + z2
        z2 = b[2] * v - a[2] * y[i]
    return y

# ----------------------------------------------------------------------------- punto fijo
def rnd_shift(v, s): return (v + (1 << (s - 1))) >> s

def int_coeffs(FR):
    """Coeficientes enteros con escala 2^FR: NA1 = -a1, A2 = a2, B0 con 4*B0 = 2^FR - NA1 + A2
    (ganancia DC EXACTAMENTE 1, ceros en z=-1 exactos). Se busca, entre los vecinos del redondeo,
    la terna que cumple la identidad y minimiza el error de la respuesta en frecuencia."""
    c = butter2(); S = 1 << FR
    na1, a2, b0 = -c['a'][1] * S, c['a'][2] * S, c['b'][0] * S
    best = None
    for dn in range(-3, 4):
        for da in range(-3, 4):
            NA1 = round(na1) + dn; A2 = round(a2) + da
            tot = S - NA1 + A2
            if tot % 4: continue
            B0 = tot // 4
            f = np.linspace(0.5, 120, 400)
            Hq = freqz((B0 / S, 2 * B0 / S, B0 / S), (1.0, -NA1 / S, A2 / S), f)
            Hi = freqz(c['b'], c['a'], f)
            err = np.max(np.abs(np.abs(Hq) - np.abs(Hi)))
            if best is None or err < best[0]: best = (err, B0, NA1, A2)
    return best[1:] + (best[0],)

class LPFix:
    def __init__(s, FR, W=12):
        s.FR = FR; s.B0, s.NA1, s.A2, s.herr = int_coeffs(FR); s.W = W
        s.lo = -(1 << (W - 1)); s.hi = (1 << (W - 1)) - 1; s.z1 = s.z2 = 0
    def prime(s, x):                    # estacionario de x constante: y = x
        S = 1 << s.FR; p = x * s.B0
        s.z1 = x * S - p                # y - p
        s.z2 = p - s.A2 * x             # exacto: A2*y/2^FR con y = x*2^FR
    def step(s, x):
        p = x * s.B0
        y = p + s.z1
        t1 = rnd_shift(s.NA1 * y, s.FR); t2 = rnd_shift(s.A2 * y, s.FR)
        s.z1, s.z2 = 2 * p + s.z2 + t1, p - t2
        o = rnd_shift(y, s.FR)
        return max(s.lo, min(s.hi, o)), y

def round_div(a, b): return (a + b // 2) // b

def ideal(x, primed=True):
    c = butter2(); b, a = c['b'], c['a']; z1 = z2 = 0.0
    if primed:
        z1 = x[0] - b[0] * x[0]; z2 = b[0] * x[0] - a[2] * x[0]
    out = []
    for v in x:
        y = b[0] * v + z1
        z1 = b[1] * v - a[1] * y + z2
        z2 = b[2] * v - a[2] * y
        out.append(y)
    return np.array(out)

def ecg_like(n, seed=1):
    rng = np.random.default_rng(seed); t = np.arange(n) / FS; sig = np.zeros(n)
    for b in np.arange(0.3, n / FS, 0.8):
        for amp, w, dt in ((-80, 0.010, -0.04), (900, 0.012, 0), (-150, 0.012, 0.04), (200, 0.06, 0.25)):
            sig += amp * np.exp(-0.5 * ((t - b - dt) / w) ** 2)
    sig += 40 * np.sin(2 * np.pi * 50 * t) + rng.normal(0, 25, n)        # red de 50 Hz + ruido
    return np.clip(np.round(sig), -2048, 2047).astype(int)

def report(FR):
    f = LPFix(FR); x = ecg_like(250 * 60); fx = LPFix(FR); fx.prime(int(x[0]))
    y = np.array([fx.step(int(v))[0] for v in x]); yi = ideal(x)
    out = dict(FR=FR, B0=f.B0, NA1=f.NA1, A2=f.A2, resp_err=float(f.herr),
               max_err=float(np.max(np.abs(y - yi))), rms=float(np.sqrt(np.mean((y - yi) ** 2))))
    # zona muerta / ciclo limite: tras un escalon la salida debe volver a EXACTAMENTE el valor final
    g = LPFix(FR); g.prime(0); ys = [g.step(1000)[0] for _ in range(400)]
    out['step_final'] = (min(ys[-100:]), max(ys[-100:]))
    g = LPFix(FR); g.prime(0); g.step(2047); ys = [g.step(0)[0] for _ in range(400)]
    out['decay_tail'] = (min(ys[-100:]), max(ys[-100:]))
    # DC exacto con x constante: salida = x para TODO x? (muestreo)
    bad = 0
    for v in range(-2048, 2048, 7):
        h = LPFix(FR); h.prime(v); o = [h.step(v)[0] for _ in range(50)]
        bad += sum(1 for q in o if q != v)
    out['dc_bad_samples'] = bad
    return out

if __name__ == '__main__':
    c = butter2()
    print("Butterworth 2.o, fc=40 Hz, fs=250 Hz: b0=%.8f a1=%.8f a2=%.8f  4*b0=%.8f  1+a1+a2=%.8f" %
          (c['b'][0], c['a'][1], c['a'][2], 4 * c['b'][0], 1 + c['a'][1] + c['a'][2]))
    print("polos: |z| = %.4f\n" % abs(cmath.sqrt(c['a'][2])))
    compare()
    print()
    h = np.array([abs(v) for v in np.zeros(1)])
    imp = lfilt(c['b'], c['a'], np.r_[1.0, np.zeros(400)]); print("sum|h| (cota de ganancia pico) = %.4f" % np.sum(np.abs(imp)))
    for FR in (8, 10, 12, 14, 16):
        print(report(FR))
