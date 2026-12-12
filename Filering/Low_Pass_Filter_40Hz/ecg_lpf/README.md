# Bloque 3 — Filtro paso bajo 40 Hz · RTL + testbench

Filtro Butterworth de 2.º orden, **fc = 40 Hz, fs = 250 Hz**, sobre las ventanas de 12 muestras que salen del
bloque 2 (`ecg_hpf`). Un solo multiplicador, 5·WIN_N+2 = 62 ciclos por ventana. Mismo contrato de interfaz que el HPF
(`flt_stb / flt_data / flt_valid / flt_primed / flt_clip / flt_overrun`, datos estables hasta la siguiente ventana aceptada).

```
ecg_lpf/
├── rtl/ecg_lpf.sv                 el filtro (comentado: ecuaciones, contrato, política de huecos)
├── model/lpf_study.py             estudio numérico (compara opciones, elige FR) + modelo bit-exacto "de oro"
├── model/gen_coeffs.py            genera B0_C, NA1_C, A2_C para otros fs/fc/FR (y Q para cascadas de 4.º orden)
├── tb/ecg_lpf_checker.sv          aserciones SVA (bind)
├── tb/ecg_lpf_cov.sv              cobertura funcional (bins propios, bind)
├── tb/ecg_lpf_tb.sv               testbench: driver, 2 modelos de referencia, scoreboard, 12 tests
└── sim/                           Makefile, main.cpp, covsum.py, cov_exclusions.txt, mutants.py
```

## Cómo ejecutarlo

```
cd sim
make run      # regresión (PASS/FAIL)
make cfg2     # segunda configuración (WIN_N=8, OUT_W=13, FR=12): el TB es paramétrico
make cov      # run + informe de cobertura de código y funcional
make lint     # verilator -Wall sobre el RTL
make waves    # con +TEST=t07 (por ejemplo) para un solo test
python3 mutants.py -j2     # test de mutaciones (~22 min con -j2)
```

Requiere Verilator 5.x (probado con 5.020) y Python 3.

## 1. El filtro (y por qué es distinto del HPF)

**Forma directa II traspuesta**, 2.º orden: `y = b0·x + z1`, `z1' = 2·b0·x − a1·y + z2`, `z2' = b0·x − a2·y`
(los ceros están en z = −1, así que b1 = 2·b0 y b2 = b0 exactos). FR = 14 bits fraccionarios:
`B0 = 2381`, `NA1 = 10994` (= −a1·2^14), `A2 = 4134`.

* **No hace falta la forma delta del HPF.** Allí los polos estaban pegados a z = 1 (1/A(1) = 6389 amplificaba los
  redondeos). Aquí los polos tienen |z| = 0,5023: el lazo no amplifica nada y la forma directa es la adecuada.
* **Ganancia DC exactamente 1.** Con los ceros en z = −1, H(1) = 4·B0 / (2^FR − NA1 + A2). Elegí B0 con la identidad
  `4·B0 = 2^FR − NA1 + A2` (se comprueba en elaboración con `$error`): una constante a la entrada es un punto fijo exacto,
  sin zona muerta ni deriva, y el "prime" es exacto.
* **Memoria corta (~10 muestras < 1 ventana).** No hay puente ni `REPRIME_WIN`: cualquier ventana inválida descarta el
  estado y la siguiente válida hace *prime* (`y = x0·2^FR`, `z1' = y − p`), de modo que la 1.ª muestra sale igual a x0.
* **Sobreimpulso:** Σ|h| = 1,13. Un escalón de fondo de escala sobrepasa el rango; el estado tiene `ZW = DATA_W+2+FR`
  bits, la salida se **satura y se marca** (`flt_clip`). El estado nunca se satura.

### ¿Es 40 Hz lo mejor? (valoración honesta)

40 Hz es el estándar para monitorización ambulatoria (ver referencias): 0,5–40 Hz en monitores (Philips) y 0,67–40 Hz
en la banda de monitorización de IEC 60601-2-27. Con el HPF de 0,5 Hz de tu bloque 2 la banda queda **0,5–40 Hz**,
coherente con esa práctica. Para detectar arritmias (RR y morfología gruesa) es una buena elección; no para
diagnóstico fino: la banda diagnóstica llega a 150 Hz y a 40 Hz **desaparecen cosas como la onda J**.

Comparativa que hice (`model/lpf_study.py`):

| Opción | −3 dB | 50 Hz | 60 Hz | 100 Hz | Retardo | Coste/muestra | Pérdida pico QRS (σ=8/12/20 ms) |
|---|---|---|---|---|---|---|---|
| **Butterworth 2.º (elegida)** | 40 Hz | −6,1 dB | −9,8 | −29,9 | 1,3–1,6 muestras | 3 mult | 7,0 / 2,1 / 0,4 % |
| Butterworth 4.º | 40 Hz | −10,1 | −18,7 | −59,8 | 2,4–2,8 | 6 mult | 5,0 / 1,6 / 0,4 % |
| FIR 31 taps | −6 dB a 40 Hz | −27,7 | −54,1 | −73,8 | **15 muestras** (fase lineal) | 16 mult + 30 de historia | 5,6 / 0,8 / 0,3 % |

**Caveat importante: 50 Hz.** Este paso bajo solo atenúa la red eléctrica 6,1 dB. Si hay interferencia de 50 Hz
real (España), este filtro **no la elimina**: hace falta un notch de 50 Hz o la cascada de 4.º orden (dos instancias;
`gen_coeffs.py` admite Q = 0,5412 y 1,3066). Es una decisión de sistema, no de este bloque: dime cuál prefieres.
Elegí 2.º orden porque es el mínimo que cumple "40 Hz, baja latencia, ganancia DC exacta" con un multiplicador.

## 2. Estrategia de verificación

| Capa | Qué comprueba | Dónde |
|---|---|---|
| Modelo **bit-exacto** (enteros de 64 bits) | cualquier cambio aritmético: redondeo, signo, anchos, política | `m_window` |
| Modelo **ideal** (double, forma directa, mismos coeficientes cuantizados) | que la forma traspuesta del RTL sea *de verdad* el biquad | `m_window`, `TOL_LSB` |
| Chequeo **estático** de coeficientes | |H| de los coeficientes cuantizados vs Butterworth analítico, y la identidad de DC | `check_coeffs` |
| Valores de oro de **otro lenguaje** | Python independiente (`lpf_study.py`): respuesta al escalón | `t01_golden` |
| **Propiedades** | |H(f)| en 9 frecuencias (1–100 Hz); DC exacta para los 4096 valores; sin desbordamiento con la entrada de peor caso | `t02`, `t10`, `t05` |
| **SVA** cada ciclo | latencia, FSM, estabilidad de salidas, rangos de y/z1/z2, política de prime, reset, contrato de entrada | `ecg_lpf_checker.sv` |
| **Cobertura funcional** | 108 escenarios de la especificación | `ecg_lpf_cov.sv` |

Tests: `t00` humo · `t01` valores de oro · `t02` respuesta en frecuencia · `t03` política de huecos (0–4 inválidas, sin
estado antiguo) · `t04` saturación (escalón en cada posición, barrido de frontera, el estado no se satura) ·
`t05` entrada de peor caso (signo de la respuesta al impulso invertida) · `t06` patrones/Nyquist ·
`t07` overrun en cada ciclo · `t08` reset asíncrono en cada ciclo · `t09` espaciado mínimo ·
`t10` exhaustivo (4096 valores: DC exacta y escalón desde 0) · `t11` aleatorio por episodios.

## 3. Resultados

| Métrica | Resultado |
|---|---|
| Regresión (`make run`) | PASS · 30 580 ventanas comparadas, 649 691 chequeos, 0 errores, 0 violaciones SVA |
| Semillas aleatorias | 32 de 32 PASS |
| `make cfg2` (WIN_N=8, OUT_W=13, FR=12, otros coeficientes) | PASS · 30 428 ventanas, 459 133 chequeos |
| Error máximo vs filtro ideal | 0,500 LSB (rms 0,218 LSB; el mínimo posible por el redondeo de salida es 0,5) |
| Respuesta en frecuencia medida vs esperada | 1 Hz: 1,0000/1,0000 · 10 Hz: 0,9987/0,9986 · 20 Hz: 0,9771/0,9770 · 40 Hz: 0,7071/0,7071 · 50 Hz: 0,4971/0,4969 · 100 Hz: 0,0318/0,0319 |
| Error de |H| de los coeficientes cuantizados | 3,3·10⁻⁶ (cota del TB: 2·10⁻⁴); DC exacta |
| Cobertura funcional | 108 / 108 bins |
| `cover property` del checker | 7 / 7 alcanzadas |
| Cobertura de código **bruta** (Verilator) | línea 93,33 % · rama 100 % · toggle 78,84 % · total **79,55 %** |
| Cobertura de código **con 4 exclusiones justificadas** (`sim/cov_exclusions.txt`) | línea 100 % · rama 100 % · toggle 100 % · total **100 %** |
| Mutación (`python3 mutants.py`) | 47 mutantes: 45 detectados (**95,7 %**); 2 supervivientes equivalentes |
| Lint | `verilator -Wall` limpio |

**Sobre la cobertura bruta (79,55 %).** Se pierde por motivos que no son agujeros de verificación: 144 bits de toggle de
`win_data[i][b]` (puerto de ENTRADA tipo array desempaquetado que Verilator 5.020 no instrumenta bien; los datos sí llegan:
la señal interna `x_sel` tiene 100 % de toggle y el scoreboard compara bit a bit), el `default` de la FSM (estado ilegal,
vigilado por SVA) y 2 bits de `opb` constantes por el valor de los coeficientes (bits 10 y 14). No he cambiado el RTL para
contentar a la herramienta. Cada exclusión está justificada en el fichero.

**Supervivientes de mutación** (ambos equivalentes): `EQUIV_reset_sin_z` y `EQUIV_reset_sin_t`. Quitar el reset de
`z1/z2` o de `t1/t2` no cambia ninguna salida: tras el reset `primed = 0` y el prime sobrescribe `z1/z2`, y `t1/t2` se
recalculan siempre antes de usarse.

## 4. Lecciones y hallazgos de verificación

* **El RTL pasó a la primera; el TB necesitó tres arreglos, todos del lado de las aserciones/oráculos:**
  (1) el `win_stb` durante el reset se contaba como aceptado en el checker; (2) una violación de `a_prime_y` solo con
  una semilla: si el productor lanza una ventana con el bloque ocupado (overrun) cambia `win_data` en ese mismo ciclo,
  antes de que `corrupt` sea visible; la aserción ahora excluye ese ciclo; (3) los valores de oro (FR = 14) se aplicaban
  también a `cfg2`, que redondea distinto: ahora solo se comprueban con los coeficientes por defecto.
* **Se perdieron dos bins al derivar el monitor del HPF** (`rst.first_after_reset_primes`, `ovr.valid_after_corrupt`):
  la cobertura funcional lo señaló (106/108) y se restauraron.
* **Lección de punto fijo:** una identidad exacta (DC = 1) vale más que muchos bits: elimina la deriva y hace
  que el *prime* sea trivialmente correcto. La cuantización de los coeficientes se compensó para cumplirla.
* **Lección de verificación:** el sobreimpulso del Butterworth hace que un escalón *válido* sature la salida; el test de
  saturación no puede asumir que "entrada en rango ⇒ salida en rango".

## 5. Referencias

* Rango de monitorización 0,67–40 Hz (ambulatoria) vs diagnóstica 0,05–150 Hz: https://medteq.squarespace.com/article/tag/e
* Ejemplo de monitor con banda 0,5–40 Hz (Philips, especificaciones): https://manualsonline.com/manuals/mfg/philips/862478.html?p=176
* IEC 60601-2-27 (equipos de monitorización de ECG) y ANSI/AAMI EC13: normas de pago; solo he leído citas en
  manuales de fabricantes, no el texto de las normas.
* P. Kligfield et al., *Recommendations for the Standardization and Interpretation of the Electrocardiogram, Part I*,
  Circulation 2007;115:1306–1324. DOI 10.1161/CIRCULATIONAHA.106.180200 (límite superior de la banda diagnóstica).
* J. Pan, W. J. Tompkins, *A Real-Time QRS Detection Algorithm*, IEEE Trans. Biomed. Eng. BME-32(3), 1985, 230–236.
  DOI 10.1109/TBME.1985.325532 (el paso bajo de ese detector es mucho más agresivo, ~11 Hz).
* La transformada bilineal con prewarping y el Butterworth de 2.º orden son DSP estándar (Oppenheim & Schafer,
  *Discrete-Time Signal Processing*): no hay un paper único del que salgan los coeficientes; se calculan con
  `model/gen_coeffs.py`.

## 6. Limitaciones

* Verilator 5.020 únicamente. Las aserciones usan solo |->, |=>, $past, $stable (sin `##N`).
* No he simulado la cadena completa validador → HPF → LPF en un solo test (cada bloque se verifica contra su
  especificación con estímulo propio). Es el siguiente paso razonable (test de integración).
* El filtro no es de fase lineal (retardo de grupo 1,3–1,6 muestras en banda) y **no suprime los 50 Hz** (−6,1 dB).
* No hay verificación formal ni análisis CDC/síntesis (área, tiempos) en este paquete.
