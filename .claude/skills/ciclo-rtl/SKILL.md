---
name: ciclo-rtl
description: Ciclo iterativo implementador → tester → revisor senior ASIC para diseñar o modificar un bloque del detector de arritmias ECG. Úsalo con /ciclo-rtl seguido de la tarea.
---
Ejecuta este ciclo para la tarea: $ARGUMENTS

1. **Especificación.** Resume en pocas líneas: bloque afectado, interfaces (puertos, anchos,
   formato de punto fijo, protocolo valid), latencia, reset y efecto en los bloques vecinos.
   Si falta algo crítico, pregúntalo antes de seguir.

2. **Modelo y tests primero.** Lanza `tester-verificacion` para crear o actualizar el modelo de
   referencia en Python, generar los vectores y escribir el testbench.

3. **Implementación.** Lanza `implementador-rtl` con la especificación, el modelo y la ruta del testbench.

4. **Verificación.** Lanza `tester-verificacion` para ejecutar lint + simulación contra el modelo,
   cobertura (`covsum.py`) y mutation testing (`mutants.py`), y la síntesis rápida si está configurada.

5. **Revisión.** Lanza `revisor-senior-asic` sobre el diff.

6. **Iterar.** Si el tester da FALLA o el revisor da CAMBIOS NECESARIOS, pasa los problemas
   Críticos e Importantes a `implementador-rtl` y vuelve al paso 4.
   **Máximo 3 rondas.** Si tras 3 rondas sigue fallando, para y explícame qué queda pendiente.

7. **Resumen final.** Archivos cambiados (incluido el README.md del módulo si cambió), resultado
   de los tests, cobertura, mutantes supervivientes, latencia, recursos/área, problemas menores
   sin corregir y suposiciones tomadas.
