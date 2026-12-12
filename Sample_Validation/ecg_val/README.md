# Validador de muestras ECG (bloque 1) — RTL corregido + testbench completo

Material para **aprender verificación de hardware** con un caso real: tu módulo
`ecg_sample_validator` (12 muestras por ventana, ADC de 12 bits).

```
ecg_val/
├── rtl/ecg_sample_validator.sv   RTL corregido (v2). Cada cambio lleva marca [FIX-n]
├── orig/ecg_sample_validator.sv  tu RTL original (v1), intacto, para comparar
├── tb/ecg_validator_tb.sv        testbench: driver + modelo + scoreboard + tests
├── tb/ecg_val_checker.sv         aserciones SVA (se acopla con `bind`)
├── tb/ecg_val_cov.sv             cobertura funcional (bins propios + covergroups opcionales)
└── sim/
    ├── Makefile                  make run | smoke | cov | waves | lint
    ├── main.cpp                  bucle de Verilator + volcado de coverage.dat
    ├── covsum.py                 resumen de cobertura de codigo y funcional
    ├── cov_exclusions.txt        exclusiones de cobertura, cada una con su justificacion
    └── mutants.py                test de mutaciones (mide la calidad del testbench)
```

## 1. Cómo ejecutarlo

Necesita Verilator ≥ 5.020 (`sudo apt install verilator`), g++ y Python 3.

```bash
cd sim
make run          # regresion completa (periodo de 24 ciclos): ~35 s la 1.a vez, 5 s despues
make smoke        # parametros REALES (40000 ciclos/muestra, calentamiento 750): ~1.5 min
make cov          # run + smoke + informe de cobertura
python3 mutants.py          # 44 mutantes: ~20 min
make run SEED=7             # otra semilla del test aleatorio
make run RTL=../orig/ecg_sample_validator.sv DEFS=+define+ORIG_RTL   # el TB contra tu v1
./build/fast/sim_fast +TEST=t13 +verilator+seed+3                    # un solo test
make waves        # genera waves.vcd (gtkwave) solo del test t13
```

Todos los tests terminan con `RESULT: PASS` o `RESULT: FAIL`. Un fallo imprime el
test, el instante y qué campo no coincide.

## 2. Arquitectura del testbench

```
 TESTS (dirigidos · exhaustivo · aleatorio · reset · timing)
        │  API de estimulo: send / miss / early / send_at / miss_late / do_reset
        ▼
 DRIVER ───── exp_slot("envie esto") ─────► MODELO DE REFERENCIA ──► cola de ventanas esperadas
   │ adc_valid / adc_data / adc_leadoff                                         │
   ▼                                                                            ▼
  DUT ─────────────── win_stb / win_* ───────────────────────────────► SCOREBOARD (compara)
   ▲ bind                  ▲ bind
 ecg_val_checker (SVA)   ecg_val_cov (cobertura funcional)
```

Ideas que ilustra cada pieza (es lo importante de este ejercicio):

| Pieza | Concepto | Dónde mirar |
|---|---|---|
| Driver con `since` | Estimulo **preciso al ciclo** respecto al temporizador del DUT; entradas que cambian en el flanco de bajada (sin carreras) y **basura en `adc_data` cuando `adc_valid=0`** | `cycle()`, `send_at()`, `miss_late()` |
| Modelo de referencia | Se escribe **desde la especificación**, a nivel de *slot*, sin reloj y con estructura distinta a la del RTL. No copia el temporizador: recibe la *intención* del test | `exp_slot()` |
| Scoreboard | Compara cada ventana que sale con la que el modelo esperaba; `win_data` solo si `win_valid=1` (contrato) | `always @(posedge clk)` |
| Oráculos independientes | Además del modelo: valores **hechos a mano** (`expect_win`, `expect_data`) y **aserciones** | `t04`, `ecg_val_checker.sv` |
| Aserciones SVA | Invariantes que deben cumplirse **cada ciclo** (protocolo, latencia, FSM, rangos) | `ecg_val_checker.sv` |
| `cover property` | Demuestran que una aserción **no es vacua** (que el escenario ocurrió) | final del checker |
| Tests dirigidos | Casos de **esquina** y **fronteras exactas** (umbral, umbral±1, `MIN_GAP`, `TIMEOUT`) | `t04…t14` |
| Test exhaustivo | Las **4096 máscaras** de huecos: con 12 posiciones se prueba *todo* | `t05` |
| Aleatorio por episodios | Estímulo realista con fallos que duran varias muestras (no ruido blanco) | `t15` |
| Cobertura de código | Línea, rama, *toggle* (Verilator) | `make cov` |
| Cobertura funcional | 130 *bins* derivados de la especificación, medidos **observando al DUT** | `ecg_val_cov.sv` |
| Exclusiones justificadas | Un punto inalcanzable se documenta, no se esconde | `cov_exclusions.txt` |
| Test de mutaciones | Rompe el RTL a propósito y comprueba que el TB lo **detecta** | `mutants.py` |

## 3. Plan de verificación (trazabilidad: requisito → test → comprobación)

| Requisito del contrato | Test | Comprobación |
|---|---|---|
| Offset binary → complemento a 2 | t03, t03b (barrido de **todos** los códigos) | modelo + `a_accept_data` |
| 1 slot por periodo; `dt ≤ MIN_GAP` es duplicado; hueco a `TIMEOUT+1` | t10, t12 | modelo + `a_dup_dropped`, `a_timeout_miss` |
| Slots *missing* cada `PERIOD_CLKS` exactos | t01, t11, t12 | `a_miss_spacing` |
| Hueco aislado interior se interpola (redondeo a −∞) | t04 (A, B), t05 | `expect_data` (53 y −97 a mano) |
| Descartar: consecutivos, > `MAX_INTERP`, extremos | t04 (C–G), t05 | `expect_win` + modelo |
| Saturación (`SAT_HI/LO` exactos, rails) | t07 | `expect_win` + modelo |
| Salto brusco (`SPIKE_TH` y `+1`, ± y tras hueco) | t06 | `expect_win` + modelo |
| Señal congelada (`FLAT_N−1`, `FLAT_N`, racha rota) | t09 | `expect_win` + modelo |
| Electrodo suelto (RUN, calentamiento, RECOV, en hueco) | t02b, t08 | modelo + `a_warm_lo`, `a_run_fault` |
| FSM calentamiento/RUN/RECOV y sus recargas | t02, t07, t08, t11 | `a_warm_*`, `a_run_*`, `a_recov_*` |
| ADC parado (`MISS_FAULT`) | t01, t11 | modelo |
| Cierre de ventana con 2 slots seguidos | t13 | `expect_win` + modelo |
| Reset asíncrono en cualquier fase | t14 | `a_reset_vals` + modelo |
| Latencia fija slot→`fin_stb`→`win_stb`; 1 ventana por `WIN_N` slots | todos | `a_fin_*`, `a_win_*`, contador de slots |
| Parámetros reales (anchos de contador) | `make smoke` | modelo |

## 4. Resultados

| Métrica | Resultado |
|---|---|
| Cobertura de código (line / branch / toggle) | 95.65 % / 100 % / 100 % (sin exclusiones: línea 95.65 %; con 5 exclusiones justificadas en `cov_exclusions.txt`: 100 %) |
| Cobertura funcional | 130 / 130 bins |
| `cover property` del checker | 6 / 6 alcanzadas |
| Semillas aleatorias | 21 de 21 PASS (≈9.7 k ventanas por ejecución) |
| Parámetros reales (`make smoke`) | PASS |
| Mutación | 44 mutantes válidos, 43 muertos, 1 superviviente (equivalente a propósito) = 97.7 % |
| RTL v2 | `verilator -Wall` limpio; `slang` sin errores ni avisos |
| Tu v1 original contra este TB | FALLA (5645 errores de scoreboard, 12806 violaciones SVA) |

## 5. Qué se encontró en tu RTL original

Cambios respecto a tu v1 (detalle en la cabecera del RTL, `FIX-1..FIX-7`):
- FIX-1: carrera al cerrar la ventana: dos `slot_stb` seguidos borraban los acumuladores del primer slot de la ventana nueva (flags perdidos; una ventana podía salir válida con una muestra en WARMUP).
- FIX-2: `MISS_FAULT`: el comentario decía "N huecos seguidos" pero el código exigía N+1 (`>` en vez de `>=`).
- FIX-3: `prev_miss` arranca en 1 tras el reset (no existe muestra previa).
- FIX-4: `FLAT_N` 8 → 50 (8 muestras iguales, 32 ms, pueden aparecer en una isoeléctrica limpia: falsos positivos).
- FIX-5/6: avisos de lint y comprobación de parámetros en elaboración.
- FIX-7: los slots "missing" consecutivos salían cada PERIOD_CLKS+1 ciclos (deriva de 1 ciclo por hueco).
Observaciones de diseño: la interpolación en la posición 0 u 11 de la ventana descarta la ventana (no hay vecino); `(a+b)>>>1` redondea hacia abajo.

## 6. Qué NO cubre este testbench (límites honestos)

* **Simulador.** Se ejecutó en Verilator 5.020, que no soporta `covergroup` ni
  secuencias SVA (`##N`). Por eso la cobertura funcional se hizo con *bins* propios.
  `ecg_val_cov.sv` incluye una versión con `covergroup` reales (`+define+USE_COVERGROUPS`)
  que **solo se ha comprobado que compila** (slang), no se ha ejecutado.
* **Cobertura de código de Verilator**: línea (por bloque), rama y *toggle*. No mide
  condición/expresión ni FSM; la FSM se cubre con *bins* funcionales (`fsm.*`, `tr.*`).
* **El modelo y el RTL pueden compartir una mala interpretación** de la especificación
  (aquí la especificación la escribí yo a partir de tu código y tus comentarios). Si algún
  requisito no es lo que querías (p. ej. no detectar un salto tras un hueco), el TB lo
  fija como correcto. Revisa la tabla de la sección 3.
* **No se verifica** CDC (sincronización de `adc_valid`, `adc_leadoff` y de la
  desaserción de `rst_n`), ni `adc_valid` mantenido varios ciclos, ni más de un canal.
* **Aleatorio con semilla.** 21 semillas probadas (todas PASS); no hay garantía formal.
  Para eso haría falta verificación formal (SymbiYosys) sobre las propiedades del checker.

## 7. Ejercicios sugeridos

1. Revierte `[FIX-1]` a mano y ejecuta `make run`: ¿qué test lo caza primero? ¿Y si
   quitas `t13`: lo caza el aleatorio? (Pista: mira cuántos `tim.b2b_late_sample` hay.)
2. Cambia `MAX_INTERP` a 1 y a 3 (`-GMAX_INTERP=1`): ¿qué falla y por qué es *correcto* que falle?
3. Añade a `mutants.py` un mutante que sobreviva y razona si es equivalente o un agujero del TB.
4. Implementa **interpolación en la posición 0** usando la última muestra de la ventana
   anterior; actualiza antes el modelo (`exp_slot`) y deja que el TB te diga qué rompiste.
5. Inyecta un fallo (`force dut.st = 2'b11`) para cubrir el `default` de la FSM y quita la exclusión.
6. Pasa `WIN_N=8` y `PERIOD_CLKS=16`: ¿qué supuestos del TB estaban fijos a 12 y 24?
7. Escribe una aserción que compruebe el 1.er slot tras reset *sin* mirar `prev_miss`.
8. Convierte el scoreboard en una clase con `mailbox` (estilo UVM) en un simulador que lo soporte.
