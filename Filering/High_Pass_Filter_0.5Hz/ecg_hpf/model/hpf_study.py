#!/usr/bin/env python3
"""
hpf_study.py -- estudio numerico del HPF Butterworth 2.o orden (fc=0.5 Hz, fs=250 Hz)
en punto fijo, forma "delta":
     y  = b0*x + z1
     z1'= 2*z1 + z2 - d1*y        (d1  = 2 + a1  ~ 0.0222)
     z2'=  -z1      + e2*y        (e2  = 1 - a2  ~ 0.0220)
(b1 = -2*b0 y b2 = b0 EXACTOS => ganancia en continua EXACTAMENTE 0 pase lo que pase con la cuantizacion)
Sirve para elegir FR (bits fraccionarios del estado) y CD (bits de d1,e2).
"""
import math, sys, random
import numpy as np

FS, FC = 250.0, 0.5

def coeffs(fc=FC, fs=FS, Q=1/math.sqrt(2)):
    K = math.tan(math.pi*fc/fs); D = 1+K/Q+K*K
    return dict(b0=1/D, a1=2*(K*K-1)/D, a2=(1-K/Q+K*K)/D, D=D, K=K)

def rnd_shift(v, s):                 # redondeo "half up" aritmetico: (v + 2^(s-1)) >> s
    return (v + (1 << (s-1))) >> s

class HPFix:
    def __init__(s, FR, CD, W=12):
        c = coeffs(); s.FR, s.CD, s.W = FR, CD, W
        s.B0 = round(c['b0']*(1<<FR))
        s.D1 = round((2+c['a1'])*(1<<CD))
        s.E2 = round((1-c['a2'])*(1<<CD))
        s.z1 = s.z2 = 0; s.lo=-(1<<(W-1)); s.hi=(1<<(W-1))-1
    def prime(s, x):
        p = x*s.B0; s.z1 = -p; s.z2 = p
    def step(s, x):
        p = x*s.B0
        y = p + s.z1
        t1 = rnd_shift(s.D1*y, s.CD); t2 = rnd_shift(s.E2*y, s.CD)
        s.z1, s.z2 = 2*s.z1 + s.z2 - t1, -s.z1 + t2
        o = rnd_shift(y, s.FR)
        return max(s.lo, min(s.hi, o)), y

def ideal(x, fc=FC, fs=FS, primed=True):
    c = coeffs(fc, fs); z1=z2=0.0; out=[]
    if primed:                                   # estado estacionario para x[0] (igual que el RTL)
        z1 = -c['b0']*x[0]; z2 = c['b0']*x[0]
    for v in x:
        y = c['b0']*v + z1
        z1 = -2*c['b0']*v - c['a1']*y + z2
        z2 =  c['b0']*v - c['a2']*y
        out.append(y)
    return np.array(out)

def ecg_like(n, seed=1):
    rng = np.random.default_rng(seed); t = np.arange(n)/FS
    sig = np.zeros(n)
    for b in np.arange(0.3, n/FS, 0.8):          # ~75 lpm
        for amp, w, dt in ((-80,0.010,-0.04),(900,0.012,0),(-150,0.012,0.04),(200,0.06,0.25)):
            sig += amp*np.exp(-0.5*((t-b-dt)/w)**2)
    sig += 300*np.sin(2*np.pi*0.2*t) + 150*np.sin(2*np.pi*0.05*t+1)   # baseline wander
    sig += rng.normal(0, 8, n)
    return np.clip(np.round(sig), -2048, 2047).astype(int)

def run(FR, CD, x, prime=True):
    f = HPFix(FR, CD); 
    if prime: f.prime(int(x[0]))
    return np.array([f.step(int(v))[0] for v in x]), f

def report(FR, CD):
    n = 250*120; x = ecg_like(n)
    y, f = run(FR, CD, x); yi = ideal(x); yi_c = np.clip(np.round(yi), -2048, 2047)
    err = y - yi
    tr = slice(250*2, None)
    out = {'FR':FR,'CD':CD,'B0':f.B0,'D1':f.D1,'E2':f.E2,
           'max_err_vs_ideal':float(np.max(np.abs(err[tr]))),
           'mean_err':float(np.mean(err[tr])), 'rms_err':float(np.sqrt(np.mean(err[tr]**2)))}
    # (a) respuesta a un escalon y retorno: decae a 0 (sin ciclo limite)?
    f2 = HPFix(FR, CD); f2.prime(0)
    ys = [f2.step(1000)[0] for _ in range(250*40)] + [f2.step(0)[0] for _ in range(250*40)]
    tail = ys[-250*10:]; out['tail_after_step'] = (min(tail), max(tail))
    # (b) decaimiento libre desde un estado grande: queda enganchado (zona muerta)?
    f3 = HPFix(FR, CD); f3.prime(0); f3.step(2047)
    ys = [f3.step(0)[0] for _ in range(250*60)]
    out['free_decay_last'] = (min(ys[-2500:]), max(ys[-2500:]))
    # (c) DC constante con prime: salida exacta 0
    f4 = HPFix(FR, CD); f4.prime(-1500); out['dc_const_max'] = max(abs(f4.step(-1500)[0]) for _ in range(20000))
    # (d) cuadrada a fondo de escala: sobreimpulso
    xs = np.where((np.arange(250*60)//(250*5))%2==0, 2047, -2048)
    ys = np.array([f.step(int(v))[1] for v in xs]) / (1<<FR)
    f5 = HPFix(FR, CD); f5.prime(int(xs[0])); ys = np.array([f5.step(int(v))[1] for v in xs])/(1<<FR)
    out['square_peak'] = float(np.max(np.abs(ys)))
    return out

if __name__ == '__main__':
    c = coeffs()
    print("coef ideales: b0=%.8f a1=%.8f a2=%.8f  d1=2+a1=%.8f e2=1-a2=%.8f  A(1)=%.3e  1/A(1)=%.0f" %
          (c['b0'], c['a1'], c['a2'], 2+c['a1'], 1-c['a2'], 1+c['a1']+c['a2'], 1/(1+c['a1']+c['a2'])))
    # L1 de la respuesta al impulso (cota de sobreimpulso en la peor entrada)
    h = ideal(np.r_[1.0, np.zeros(250*200-1)], primed=False); print("sum|h| = %.4f  (cota de ganancia pico)" % np.sum(np.abs(h)))
    for FR, CD in [(8,16),(9,16),(10,16),(10,18),(11,18),(12,16),(12,18),(12,20),(14,20),(16,24)]:
        r = report(FR, CD); print(r)
