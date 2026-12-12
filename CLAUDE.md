# ASIC detector de arritmias ECG

<!-- Rellena los TODO. Claude lee este archivo al empezar cada sesión. -->

## Contexto
- Objetivo: ASIC de bajo consumo que detecta arritmias a partir de la señal ECG.
- Tecnología / PDK: TODO (p. ej. TSMC 65 nm, UMC 180 nm, SKY130, GF180)
- Flujo: TODO (p. ej. Cadence Genus/Innovus, Synopsys DC/ICC2, OpenLane/OpenROAD)
- Simulador: Verilator.
- Reset: TODO (p. ej. `rst_n` asíncrono activo bajo, con liberación síncrona)

## Parámetros del sistema (NO son definitivos: todo debe ser parametrizable)
Valores por defecto actuales; pueden cambiar en cualquier momento:

| Parámetro      | Valor actual        | Notas                                              |
|----------------|---------------------|----------------------------------------------------|
| `FS_HZ`        | 250                 | Frecuencia de muestreo del ECG. Puede ser variable. |
| `WINDOW_LEN`   | 12                  | Muestras por ventana.                              |
| ADC            | 10 MHz              | TODO: aclarar si es el reloj del ADC o su tasa de salida antes de diezmar a `FS_HZ`. |
| `DATA_W`       | TODO                | Bits por muestra del ADC.                          |
| `CLK_HZ`       | sin decidir         | Reloj del sistema. El diseño no debe depender de un valor concreto. |

Reglas:
- Ningún valor de esta tabla se escribe "a mano" en el RTL: se usan `parameter` y los valores
  derivados (contadores, umbrales en muestras, anchos) se calculan a partir de ellos
  (`$clog2`, `localparam`).
- Los tiempos fisiológicos (periodo refractario ~200 ms, ventanas de búsqueda, etc.) se expresan
  en milisegundos en un parámetro y se convierten a muestras con `FS_HZ`, nunca como número de
  muestras fijo.
- El procesado avanza con el pulso `valid` de muestra nueva, no contando ciclos de reloj: así el
  diseño funciona igual con cualquier `CLK_HZ` y con `FS_HZ` variable.
- Si `FS_HZ` puede cambiar en funcionamiento (no solo en síntesis), TODO: decidir si se pasa como
  registro de configuración en lugar de `parameter`.
- El modelo de referencia en Python usa los mismos parámetros (leídos de un único sitio, p. ej.
  `params.py` / `params.vh`) para que RTL y modelo no se desincronicen.
- El ECG va a cientos de Hz: hay muchísimo margen temporal, así que se prioriza potencia y área sobre velocidad.

## Arquitectura (cadena de procesado)
Cada carpeta es un bloque de la cadena. TODO: confirma el orden y la interfaz entre bloques.
1. `Filering/`                  → filtrado (paso banda, eliminación de 50/60 Hz, derivada…)
2. `QRS_Detector/`              → detección de complejos QRS
3. `Sample_Validation/`         → validación de muestras / latidos
4. `Caracterisation_Decisition/`→ extracción de características y decisión de arritmia
5. `Quality&Output/`            → calidad de la señal y salida

Interfaz entre bloques: TODO (p. ej. `data[N-1:0]` + `valid` de un ciclo por muestra).
Formato punto fijo entre bloques: TODO (p. ej. Q1.11 con signo).
Antes de cambiar una interfaz entre bloques, avisa: afecta a otros bloques.

## Estructura de cada módulo
Cada módulo vive en `<Bloque>/[<Submódulo>/]<modulo>/`, p. ej.
`Filering/High_Pass_Filter_0.5Hz/ecg_hpf/`, `Filering/Low_Pass_Filter_40Hz/ecg_lpf/`,
`Sample_Validation/ecg_val/`. Dentro:
- `README.md`  → especificación del módulo. Léelo antes de tocar nada y actualízalo si cambia el diseño.
- `model/`     → modelo en Python: `gen_coeffs.py` (coeficientes) y `*_study.py` (estudio / referencia).
- `rtl/`       → SystemVerilog sintetizable (`<modulo>.sv`).
- `tb/`        → `<modulo>_tb.sv` (testbench), `<modulo>_checker.sv` (comprobador/scoreboard),
                 `<modulo>_cov.sv` (cobertura funcional).
- `sim/`       → `Makefile`, `main.cpp` (harness de Verilator), `covsum.py` (resumen de cobertura),
                 `cov_exclusions.txt`, `mutants.py` + `mutants_report.txt` (mutation testing).
Módulos nuevos (p. ej. en `QRS_Detector/`, `Caracterisation_Decisition/`, `Quality&Output/`)
siguen exactamente esta misma estructura; usa `ecg_hpf` como plantilla.
TODO: `Sample_Validation/ecg_sample_validator.sv` parece una copia suelta de
`Sample_Validation/ecg_val/rtl/ecg_sample_validator.sv`: confirmar cuál es la buena y no editar la otra.

## Cómo verificar (los agentes DEBEN usar estos comandos)
- Entorno Python: `source <ruta>/.venv/bin/activate`  TODO
Todo se lanza desde la carpeta `sim/` del módulo con su Makefile (Verilator + `main.cpp`).
TODO: confirmar los nombres reales de los objetivos leyendo los Makefiles:
- Lint:            `verilator --lint-only -Wall rtl/<modulo>.sv`  (o `make lint`)
- Simulación:      `cd "<ruta>/sim" && make`  (o `make sim`)
- Cobertura:       `make cov` y `python covsum.py`  (exclusiones en `cov_exclusions.txt`)
- Mutation testing:`python mutants.py`  → `mutants_report.txt`
- Parámetros:      `-G<PARAM>=<valor>` en las opciones de Verilator del Makefile (p. ej. `-GFS_HZ=500`).

Criterio de "terminado" para un módulo:
1. Lint sin avisos (o justificados).
2. Simulación PASA contra el modelo de referencia.
3. Cobertura funcional y de líneas sin huecos nuevos (o exclusiones justificadas en `cov_exclusions.txt`).
4. Mutation testing: ningún mutante nuevo que sobreviva sin justificar.
No añadas exclusiones de cobertura ni des mutantes por "equivalentes" solo para que pase: justifícalo.
- Modelo de referencia / vectores: TODO (p. ej. `python <bloque>/model/gen_vectors.py`)
- Síntesis rápida (área/potencia orientativa): TODO (p. ej. `yosys -p "synth -top <top>; stat" rtl/*.sv`
  o el script de Genus/DC)

Un cambio NO está terminado hasta que pasa lint + simulación con comparación contra el modelo de referencia.
Nunca des por buena una simulación que no has ejecutado.
Las rutas tienen espacios ("Digital Design", "Quality&Output"): entrecomíllalas siempre en los comandos.

## Normas Verilog para ASIC
- 100% sintetizable: nada de `initial` en RTL, nada de `#retardos`, nada de primitivas de FPGA.
- `` `default_nettype none `` al principio de cada archivo y `` `default_nettype wire `` al final.
- Secuencial: `always @(posedge clk or negedge rst_n)` con `<=`; TODOS los flops con reset
  (salvo los de datos que se decida explícitamente no resetear, y entonces se comenta).
- Combinacional: `always @(*)` con `=` y valor por defecto para todas las salidas → cero latches.
- Un único dominio de reloj salvo que se indique; si hay más, CDC con sincronizadores de 2 flops.
- Nada de relojes generados con lógica ni de puertas en el reloj: el clock gating se hace con
  la celda ICG de la librería (o se deja que lo inserte la herramienta de síntesis).
- FSM: `localparam`, `case` con `default`, estado ilegal → vuelve a IDLE.
- Anchos explícitos, sin truncados implícitos; cuidado con `signed` y la extensión de signo.
- Parámetros para anchos y longitudes de filtro; nada de números mágicos.

## Normas de bajo consumo y área
- La señal llega a cientos de Hz: preferir arquitecturas serie (un multiplicador compartido,
  multiplexado en el tiempo) a paralelas, salvo que se justifique.
- Evitar multiplicadores: coeficientes en potencias de 2 o shift-add cuando sea posible.
- Habilitar registros solo cuando hay muestra nueva (`if (valid)`), para que la síntesis
  pueda insertar clock gating.
- Minimizar el tamaño de buffers/memorias de ventana; justificar cada bit de ancho.
- Saturación en vez de desbordamiento (wrap-around) en acumuladores y filtros.

## Aritmética de punto fijo
- Cada señal documentada con su formato (p. ej. `// Q3.9 con signo`).
- El RTL debe ser bit-exacto con el modelo de referencia en Python.
- Redondeo y saturación explícitos e iguales en modelo y RTL.

## Flujo de trabajo con agentes
- `implementador-rtl` escribe o modifica RTL y el modelo de referencia si hace falta.
- `tester-verificacion` escribe testbenches/vectores y ejecuta simulaciones.
- `revisor-senior-asic` revisa sin editar y devuelve problemas priorizados.
- Para tareas medianas o grandes usa `/ciclo-rtl <tarea>`.
