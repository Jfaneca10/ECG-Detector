#!/usr/bin/env python3
"""gen_coeffs.py -- coeficientes enteros del HPF Butterworth 2.o orden (forma delta).
Uso: python3 gen_coeffs.py [fs] [fc] [FR] [CD]     (por defecto 250 0.5 14 20)
Imprime los parametros B0_C, D1_C, E2_C para ecg_hpf.sv y comprueba la estabilidad."""
import math, sys
fs = float(sys.argv[1]) if len(sys.argv) > 1 else 250.0
fc = float(sys.argv[2]) if len(sys.argv) > 2 else 0.5
FR = int(sys.argv[3]) if len(sys.argv) > 3 else 14
CD = int(sys.argv[4]) if len(sys.argv) > 4 else 20
Q  = 1/math.sqrt(2)
K  = math.tan(math.pi*fc/fs); D = 1 + K/Q + K*K
b0 = 1/D; a1 = 2*(K*K-1)/D; a2 = (1-K/Q+K*K)/D
B0, D1, E2 = round(b0*2**FR), round((2+a1)*2**CD), round((1-a2)*2**CD)
print(f"fs={fs} fc={fc} FR={FR} CD={CD}")
print(f"b0={b0:.9f} a1={a1:.9f} a2={a2:.9f}  d1={2+a1:.9f} e2={1-a2:.9f}")
print(f"parameter int B0_C = {B0},  D1_C = {D1},  E2_C = {E2}")
# polos efectivos con los coeficientes cuantizados
d1, e2 = D1/2**CD, E2/2**CD
disc = (2-d1)**2 - 4*(1-e2)
import cmath
p = [((2-d1) + s*cmath.sqrt(disc))/2 for s in (1, -1)]
print("polos efectivos:", [f"{abs(x):.6f}" for x in p], " (|z|<1 => estable)")
assert all(abs(x) < 1 for x in p)
