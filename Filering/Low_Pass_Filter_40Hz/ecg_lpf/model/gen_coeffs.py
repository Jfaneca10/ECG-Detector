#!/usr/bin/env python3
"""gen_coeffs.py -- coeficientes enteros del paso bajo Butterworth 2.o orden para ecg_lpf.sv.
Uso: python3 gen_coeffs.py [fs] [fc] [FR] [Q]     (por defecto 250 40 14 0.70710678)
  Q = 0.5411961 y 1.3065630 dan las dos secciones de un Butterworth de 4.o orden (instanciar 2 ecg_lpf en serie).
Impone 4*B0 = 2^FR - NA1 + A2 (ganancia en continua EXACTAMENTE 1) buscando entre los vecinos del redondeo
la terna que minimiza el error de la respuesta en frecuencia."""
import math, sys, cmath
import numpy as np
fs = float(sys.argv[1]) if len(sys.argv) > 1 else 250.0
fc = float(sys.argv[2]) if len(sys.argv) > 2 else 40.0
FR = int(sys.argv[3]) if len(sys.argv) > 3 else 14
Q  = float(sys.argv[4]) if len(sys.argv) > 4 else 1 / math.sqrt(2)
K  = math.tan(math.pi * fc / fs); D = 1 + K / Q + K * K
b0, a1, a2 = K * K / D, 2 * (K * K - 1) / D, (1 - K / Q + K * K) / D
S = 1 << FR

def resp(B0, NA1, A2, f):
    z = np.exp(-1j * 2 * np.pi * f / fs)
    return (B0 / S) * (1 + 2 * z + z * z) / (1 - NA1 / S * z + A2 / S * z * z)

f = np.linspace(0.5, fs / 2 - 1, 400)
ideal = (b0) * (1 + 2 * np.exp(-1j * 2 * np.pi * f / fs) + np.exp(-2j * 2 * np.pi * f / fs)) / \
        (1 + a1 * np.exp(-1j * 2 * np.pi * f / fs) + a2 * np.exp(-2j * 2 * np.pi * f / fs))
best = None
for dn in range(-4, 5):
    for da in range(-4, 5):
        NA1 = round(-a1 * S) + dn; A2 = round(a2 * S) + da
        tot = S - NA1 + A2
        if tot % 4 or tot <= 0: continue
        B0 = tot // 4
        err = float(np.max(np.abs(np.abs(resp(B0, NA1, A2, f)) - np.abs(ideal))))
        if best is None or err < best[0]: best = (err, B0, NA1, A2)
err, B0, NA1, A2 = best
print(f"fs={fs} fc={fc} FR={FR} Q={Q:.7f}")
print(f"b0={b0:.9f} a1={a1:.9f} a2={a2:.9f}   4*b0={4*b0:.9f}  1+a1+a2={1+a1+a2:.9f}")
print(f"parameter int B0_C = {B0},  NA1_C = {NA1},  A2_C = {A2}   (error max de |H| vs ideal: {err:.2e})")
assert 4 * B0 == S - NA1 + A2
disc = (NA1 / S) ** 2 - 4 * A2 / S
p = [((NA1 / S) + s * cmath.sqrt(disc)) / 2 for s in (1, -1)]
print("polos efectivos |z|:", [f"{abs(x):.5f}" for x in p]); assert all(abs(x) < 1 for x in p)
