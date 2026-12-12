# Bloque 2 — Filtro paso alto (línea base) · RTL + testbench

Filtro Butterworth de 2.º orden, **fc = 0,5 Hz, fs = 250 Hz**, sobre las ventanas de 12 muestras
que salen del bloque 1 (`ecg_sample_validator`). Un solo multiplicador, 62 ciclos por ventana.

```
ecg_hpf/
├── rtl/ecg_hpf.sv                 el filtro (comentado: ecuaciones, contrato, política de huecos)
├── model/hpf_study.py             estudio numérico en Python (elige FR y CD) + modelo bit-exacto "de oro"
├── model/gen_coeffs.py            genera B0_C, D1_C, E2_C para otros fs/fc/FR/CD
├── tb/ecg_hpf_checker.sv          aserciones SVA (bind)
├── tb/ecg_hpf_cov.sv              cobertura funcional (bins propios, bind)
├── tb/ecg_hpf_tb.sv               testbench: driver, 2 modelos de referencia, scoreboard, 12 tests
└── sim/                           Makefile, main.cpp, covsum.py, cov_exclusions.txt, mutants.py
```

## Cómo ejecutarlo

```
cd sim
make run          # regresión completa (~25 s)        -> RESULT: PASS
make cfg2         # OTRA configuración (WIN_N=8, OUT_W=13, REPRIME_WIN=2, FR=12, CD=18)
make cov          # run + informe de cobertura (código + funcional)
make SEED=7 run   # otra semilla
python3 mutants.py -j2     # test de mutaciones (~20 min)
make waves        # VCD de t07_overrun para gtkwave
```
Necesita Verilator ≥ 5.020 y Python 3.

## 1. El filtro

Ecuaciones (forma **delta**; enteros con signo; `x` en LSB del ADC, `y`, `z` con 2^FR):

```
p   = x · B0
y   = p + z1
z1' = 2·z1 + z2 − round(D1·y / 2^CD)
z2' =  −z1      + round(E2·y / 2^CD)
out = sat( round(y / 2^FR) )
```
con `B0 = round(b0·2^14)`, `D1 = round((2+a1)·2^20)`, `E2 = round((1−a2)·2^20)`.

**Por qué esta forma y no el biquad directo** (esto es lo que más se aprende de este bloque):

1. Los polos están en z ≈ 0,991. El denominador en continua vale `A(1) = 1 + a1 + a2 = 1,565·10⁻⁴`,
   o sea `1/A(1) = 6389`: cualquier error de redondeo *dentro del lazo* se multiplica por ~6400 en DC.
   Con FR = 8 y CD = 16 el filtro daba hasta 6,8 LSB de error frente al ideal; con FR = 14 y CD = 20 el error
   total es 0,56 LSB, de los cuales 0,5 son el redondeo de la salida (el error interno es ~0,06 LSB).
2. `a1 = −1,982` y `a2 = 0,982` son casi −2 y 1. Escribiéndolos como `−2 + d1` y `1 − e2` los coeficientes
   que se cuantizan valen ~0,0178 y no necesitan bits enteros: con el mismo ancho de operando del multiplicador
   (15 bits) el paso de cuantización es 2^-20 en vez de ~2^-13 (a1 necesita 2 bits enteros): ~100× más fino.
3. `b1 = −2·b0` y `b2 = b0` se imponen **exactos**: el cero en z = 1 no depende de la cuantización
   → ganancia en continua exactamente 0 (el test `t10` lo comprueba para los 4096 valores de entrada).
4. El estado **no se satura ni se redondea a 12 bits**; solo la salida se redondea (una vez) y satura.
5. Cota teórica de desbordamiento: `Σ|h| = 2,417` → |y| ≤ 4948 LSB = 13 bits + 14 fraccionarios + signo
   = 28 bits; el RTL usa 29. `t05_worst` aplica la entrada que maximiza |y| y la aserción `a_range_*`
   comprueba cada ciclo que no se usan los 2 bits altos.

**Hallazgo — cancelación catastrófica en los coeficientes.** `A(1) = D1 − E2` es la diferencia de dos
números de 15 bits que valen casi lo mismo: equivale a solo ~164 pasos de cuantización. Redondear
D1 y E2 por separado desplaza el corte hasta ±0,07 % en ganancia a 0,1–0,25 Hz (7,5·10⁻⁴ medido).
Es irrelevante para ECG, pero por eso el testbench separa dos fuentes de error (ver §3, "dos oráculos").

**Política de huecos** (el bloque 1 marca ventanas inválidas; el filtro tiene memoria de ~0,3 s):
puente (se alimenta la última muestra buena) hasta REPRIME−1 ventanas inválidas, congelar el estado
después, y re-inicializar ("prime": estado estacionario de la 1.ª muestra, `out[0] = 0`) tras ≥ REPRIME_WIN
inválidas, tras un reset o tras un overrun. Detalle y contrato en la cabecera del RTL.

## 2. ¿Paso alto o paso bajo primero?

Con aritmética exacta el orden **no cambia** la respuesta total (dos filtros LTI conmutan). Lo que cambia
es la aritmética finita y dónde viven los casos de fallo. Razones para empezar por el paso alto aquí:

* **Su especificación no depende del detector QRS.** 0,5 Hz es la deriva de línea base; el paso bajo
  (¿40 Hz?, ¿notch de 50 Hz?, ¿banda 5–15 Hz de Pan–Tompkins?) depende de qué algoritmo vayas a usar después.
* **La memoria larga (τ = 0,3 s) queda pegada a la política de huecos del bloque 1.** El paso bajo típico es
  un FIR corto que olvida en pocas muestras tras un hueco; el IIR del paso alto es el que necesita
  puente/prime. Así esa decisión vive en un solo bloque.
* **El ruido de redondeo del paso alto (0,29 LSB rms) lo filtra después el paso bajo.** Con el orden
  inverso, el redondeo del paso alto sería lo último que ve el detector.

No hay ninguna ventaja de bits ni de ganancia (ambos tienen ganancia ≤ 1 en su banda de paso). Si
más adelante eliges un paso bajo con ganancia > 1 (p. ej. el de Pan–Tompkins, ganancia 36), conviene que
vaya **después** del paso alto: la señal ya llega sin la deriva, que es lo que más rango consume.

## 3. Estrategia de verificación

| Capa | Qué comprueba | Dónde |
|---|---|---|
| Modelo **bit-exacto** (enteros de 64 bits) | cualquier cambio aritmético: redondeo, signo, anchos, política | `m_window` |
| Modelo **ideal** (double, forma directa, mismos coeficientes cuantizados) | que la forma delta/serie del RTL sea *de verdad* el biquad (si me equivocara en el álgebra, el modelo bit-exacto heredaría el error) | `m_window`, `TOL_LSB` |
| Chequeo **estático** de coeficientes | respuesta de los coeficientes cuantizados vs Butterworth analítico (cota 1,5·10⁻³) | `check_coeffs` |
| Valores de oro de **otro lenguaje** | Python independiente (`hpf_study.py`) | `t01_golden` |
| **Propiedades** | −3 dB en 0,5 Hz y |H(f)| en 6 frecuencias; DC → 0 exacto sin zona muerta; sin desbordamiento con la entrada de peor caso | `t02`, `t01`, `t05`, `t10` |
| **SVA** cada ciclo | latencia exacta (`flt_stb == acc_sh[LAT-1]`), FSM, estabilidad de salidas, rangos, reset, contrato de entrada | `ecg_hpf_checker.sv` |
| **Cobertura funcional** | 118 escenarios de la especificación | `ecg_hpf_cov.sv` |

Tests: `t00` humo · `t01` valores de oro · `t02` respuesta en frecuencia · `t03` política de huecos (g = 0..R+3, puente, estado intacto) ·
`t04` saturación en cada posición y frontera exacta · `t05` entrada de peor caso · `t06` patrones/cuadradas/Nyquist ·
`t07` **overrun en cada ciclo de la ventana** · `t08` **reset asíncrono en cada ciclo** con fase aleatoria ·
`t09` espaciado mínimo (62 ciclos) y variaciones · `t10` **exhaustivo en la entrada** (4096 valores × prime y escalón) ·
`t11` aleatorio por episodios (ventanas válidas/inválidas, 8 tipos de señal, overruns, resets).

El estímulo **supera lo que el bloque 1 puede generar** (saltos de 4095, cuadradas a fondo de escala, solapamiento
de ventanas): un bloque se verifica contra su especificación, no contra lo que "seguro que le llega".

## 4. Resultados

| Métrica | Resultado |
|---|---|
| Regresión (`make run`) | PASS · 55 937 ventanas comparadas, ~697 000 chequeos, 0 errores, 0 violaciones SVA |
| Semillas aleatorias | 32 de 32 PASS |
| Otra configuración (`make cfg2`: WIN_N=8, OUT_W=13, REPRIME_WIN=2, FR=12, CD=18) | PASS (el TB es paramétrico) |
| Error máximo vs filtro ideal | 0,536 LSB (rms 0,216 LSB; el mínimo posible por el redondeo de salida es 0,5 / 0,289) |
| Respuesta en frecuencia medida vs Butterworth | 0,25 Hz: 0,2427 (esp. 0,2425) · 0,5 Hz: 0,7071 · 1 Hz: 0,9700 (0,9701) · 2 Hz: 0,9979 (0,9981) · 10 Hz y 50 Hz: 1,000 |
| Error de ganancia de los coeficientes cuantizados | 7,5·10⁻⁴ máx. (cota del TB: 1,5·10⁻³) |
| Cobertura funcional | 118 / 118 bins |
| `cover property` del checker | 7 / 7 alcanzadas |
| Cobertura de código **bruta** (Verilator) | línea 93,75 % · rama 100 % · toggle 79,72 % · total **80,56 %** |
| Cobertura de código **con 4 exclusiones justificadas** (`sim/cov_exclusions.txt`) | línea 100 % · rama 100 % · toggle 100 % · total **100 %** |
| Mutación (`python3 mutants.py`) | 48 mutantes: 46 detectados (**95,8 %**); 2 supervivientes equivalentes |
| Lint | `verilator -Wall` limpio |

**Sobre la cobertura bruta (80,56 %).** Se pierde por dos motivos que no son agujeros de verificación:
(1) 144 bits de toggle son `win_data[i][b]`, un puerto de ENTRADA tipo array desempaquetado que Verilator 5.020
no instrumenta bien — los datos sí llegan: la señal interna `x_sel` (mux de `win_data[idx]`) tiene 100 % de toggle y el
scoreboard compara bit a bit; (2) el `default` de la FSM (estado ilegal, vigilado por SVA) y 2 bits de `opb` que son
constantes por el valor de los coeficientes. Sin esas exclusiones la cobertura es la de la tabla (80,56 %);
no he cambiado el RTL para "contentar" a la herramienta.

**Supervivientes de mutación** (ambos justificados):
`EQUIV_reset_sin_z` y `EQUIV_reset_sin_gap`: quitar el reset de `z1/z2` o de `gap_cnt` no cambia ninguna salida,
porque tras el reset `primed = 0` y la primera ventana válida sobrescribe esos registros.

## 5. Lecciones y hallazgos de verificación

* **El RTL no tenía fallos funcionales; el TB sí tuvo (y los cazó el propio flujo):**
  `int'(real)` en SystemVerilog **redondea**, no trunca (mi cálculo de periodos daba 1001 en vez de 1000 muestras y
  la medida de ganancia salía un 0,2 % mal); la semilla 10 reveló un contador de overruns que contaba dos veces
  el mismo ciclo; dos oráculos distintos (bit-exacto e ideal) obligaron a separar el error de redondeo del error
  de cuantizar coeficientes.
* **La mutación detectó código redundante:** el mutante "un overrun en S_DONE también corrompe" sobrevivía porque
  S_DONE lee el valor viejo de `corrupt`. La guarda `st != S_DONE` era lógica inútil → se eliminó del RTL.
* **La mutación detectó un hueco de aserciones:** "el puente cubre un hueco más" no cambia ninguna salida (ese estado
  se descarta al re-inicializar). Solo la aserción de caja blanca `a_mode_policy` lo ve: ahora fija la política completa.
* **Lección de punto fijo:** no basta con "muchos bits": con polos en 0,991 el lazo amplifica x6389 los redondeos
  y A(1) = D1 − E2 sufre cancelación; hay que elegir FR/CD con un estudio (`model/hpf_study.py`) y no por intuición.
* **Lección de verificación:** un modelo bit-exacto escrito por la misma persona hereda sus errores de álgebra; por eso
  hay un modelo ideal con otra estructura, valores de oro en Python y propiedades físicas (−3 dB en 0,5 Hz).

## 6. Referencias

* J. Pan, W. J. Tompkins, *A Real-Time QRS Detection Algorithm*, IEEE Trans. Biomed. Eng. BME-32(3), 1985, 230–236.
  DOI 10.1109/TBME.1985.325532 — PDF: https://people.ece.cornell.edu/land/courses/ece5030/labs/s2014/Pan_Tompkins.pdf
  (contexto del detector QRS; usa un paso alto de ~5 Hz sobre 200 Hz, más agresivo que el de 0,5 Hz de este bloque).
* P. Kligfield et al., *Recommendations for the Standardization and Interpretation of the Electrocardiogram, Part I*,
  Circulation 2007;115:1306–1324. DOI 10.1161/CIRCULATIONAHA.106.180200 —
  https://www.rigacci.org/wiki/lib/exe/fetch.php/tecnica/misc/ecg90a/standardization-of-electrocardiogram.pdf
  (frecuencia de corte inferior: 0,05 Hz, o hasta 0,67 Hz con filtros digitales lineales de fase cero).
* La transformada bilineal con prewarping y el Butterworth de 2.º orden son DSP estándar
  (p. ej. Oppenheim & Schafer, *Discrete-Time Signal Processing*): no hay un paper único del que salgan los coeficientes;
  se calculan con `model/gen_coeffs.py`.

## 7. Limitaciones

* Verilator 5.020 únicamente. Las aserciones usan solo |->, |=>, $past, $stable (sin `##N`).
* **Cobertura de código bruta de Verilator: ver §4** — los puertos de entrada tipo array desempaquetado
  no se instrumentan bien (144 bits); está excluido con justificación.
* El filtro IIR de 0,5 Hz **no es de fase cero**: para medir ST con rigor diagnóstico la AHA recomienda 0,05 Hz.
  Para detección de arritmias (RR, morfología gruesa) es el compromiso habitual de monitorización.
* No hay verificación formal ni análisis CDC/síntesis (área, tiempos) en este paquete.
