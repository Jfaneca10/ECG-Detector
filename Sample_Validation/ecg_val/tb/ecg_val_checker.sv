`timescale 1ns/1ps
// ============================================================================
// ecg_val_checker.sv  --  Aserciones (SVA) del validador de muestras
// ============================================================================
// Se acopla al DUT con `bind` (ver ecg_validator_tb.sv): el RTL no se toca.
// Los puertos del checker se conectan POR NOMBRE (.*) a puertos y senales
// internas del DUT -> son aserciones de "caja blanca".
//
// POR QUE ASERCIONES ADEMAS DEL SCOREBOARD:
//   * El scoreboard compara resultados de ventana contra un modelo (nivel
//     transaccion). Solo ve lo que el modelo predice.
//   * Las aserciones vigilan CADA CICLO propiedades que deben cumplirse siempre
//     (invariantes, protocolo, latencias) aunque el estimulo sea aleatorio y el
//     modelo no lo contemple. Si el DUT hace algo raro, lo cazan en el ciclo
//     exacto y no 20 ventanas mas tarde.
//
// Solo se usa el subconjunto de SVA que soportan todos los simuladores:
//   |->  (solapada)  |=>  (siguiente ciclo)  $past  $stable  $rose  cover property
// (sin secuencias ##N, para que tambien corra en Verilator 5.020).
//
// Para el RTL original (v1) compilar con +define+ORIG_RTL: ahi MISS_FAULT
// significa "N+1 huecos" y el contador satura en MISS_FAULT+1.
// ============================================================================
module ecg_val_checker
  import ecg_val_pkg::*;
#(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int PERIOD_CLKS = 40000,
  parameter int FLAT_N      = 50,
  parameter int WARMUP_N    = 750,
  parameter int RECOV_N     = 125,
  parameter int MAX_INTERP  = 2,
  parameter int MISS_FAULT  = 4
)(
  input logic                       clk,
  input logic                       rst_n,
  // puertos del DUT
  input logic                       adc_valid,
  input logic [DATA_W-1:0]          adc_data,
  input logic                       adc_leadoff,
  input logic                       win_stb,
  input logic signed [DATA_W-1:0]   win_data [WIN_N],
  input logic                       win_valid,
  input logic                       win_interp,
  input logic [$clog2(WIN_N+1)-1:0] win_nbad,
  input logic [CAUSE_W-1:0]         win_cause,
  // senales internas del DUT
  input logic                       slot_stb,
  input logic                       slot_miss,
  input logic signed [DATA_W-1:0]   slot_data,
  input logic [$clog2(PERIOD_CLKS + PERIOD_CLKS/2 + 1)-1:0] tmr,
  input logic [1:0]                 st,
  input logic [$clog2(((WARMUP_N > RECOV_N) ? WARMUP_N : RECOV_N) + 1)-1:0] wcnt,
  input logic [$clog2(WIN_N)-1:0]   idx,
  input logic                       fin_stb,
  input logic                       hard_fault,
  input logic                       f_lo,
  input logic [$clog2(FLAT_N+1)-1:0]       run,
  input logic [$clog2(MISS_FAULT+2)-1:0]   miss_run
);

  localparam int TIMEOUT = PERIOD_CLKS + PERIOD_CLKS/2;
  localparam int MIN_GAP = PERIOD_CLKS/2;
  localparam int MAXC    = (WARMUP_N > RECOV_N) ? WARMUP_N : RECOV_N;
`ifdef ORIG_RTL
  localparam int MISS_MAX = MISS_FAULT + 1;
`else
  localparam int MISS_MAX = MISS_FAULT;
`endif
  localparam int ST_WARMUP = 0, ST_RUN = 1, ST_RECOV = 2;

  int unsigned errors = 0;

  // Registro de fallos. Va en una funcion porque Verilator 5.020 da un error
  // interno si el bloque else de la asercion modifica la variable directamente.
  function automatic void fail(input string name);
    errors++;
    if (errors <= 20) $display("[SVA] %s violada t=%0t", name, $time);
  endfunction

  // Todas las aserciones: se cuentan los fallos (no se aborta la simulacion
  // para poder ver varios fallos en una misma ejecucion).
  `define CHK(name, prop) \
    name: assert property (@(posedge clk) disable iff (!rst_n) prop) \
      else fail(`"name`");

  // ventana de salida empaquetada para poder usar $stable
  logic [WIN_N*DATA_W-1:0] win_flat;
  always_comb for (int i = 0; i < WIN_N; i++) win_flat[i*DATA_W +: DATA_W] = win_data[i];

  // ---------------------------------------------------------------- 1. salida
  // El strobe es un pulso de 1 ciclo.
  `CHK(a_win_pulse,     win_stb |=> !win_stb)
  // win_valid => sin ninguna causa
  `CHK(a_valid_clean,   (win_stb && win_valid) |-> (win_cause == '0))
  // reparada => valida
  `CHK(a_interp_valid,  (win_stb && win_interp) |-> win_valid)
  // invalida => al menos una causa (nunca "invalida sin explicacion")
  `CHK(a_invalid_cause, (win_stb && !win_valid) |-> (win_cause != '0))
  `CHK(a_nbad_range,    win_stb |-> (win_nbad <= WIN_N))
  `CHK(a_clean_nbad,    (win_stb && win_valid && !win_interp) |-> (win_nbad == 0))
  `CHK(a_interp_nbad,   (win_stb && win_interp) |-> (win_nbad >= 1 && win_nbad <= MAX_INTERP))
  // las salidas solo cambian cuando se publica una ventana nueva
  `CHK(a_outputs_hold,  !win_stb |-> ($stable(win_valid) && $stable(win_interp) &&
                                      $stable(win_nbad)  && $stable(win_cause)  &&
                                      $stable(win_flat)))

  // Reset ASINCRONO: mientras rst_n=0 todas las salidas estan a 0 (sin disable iff).
  a_reset_vals: assert property (@(posedge clk)
      !rst_n |-> (!win_stb && !win_valid && !win_interp && win_nbad == 0 &&
                  win_cause == '0 && win_flat == '0))
    else fail("a_reset_vals");

  // ----------------------------------------------------- 2. latencia pipeline
  // ultimo slot -> fin_stb (+1) -> win_stb (+2): latencia FIJA
  `CHK(a_fin_after_last, (slot_stb && idx == ($clog2(WIN_N))'(WIN_N-1)) |=> fin_stb)
  `CHK(a_fin_only_last,  fin_stb |-> $past(slot_stb && idx == ($clog2(WIN_N))'(WIN_N-1)))
  `CHK(a_win_after_fin,  fin_stb |=> win_stb)
  `CHK(a_win_only_fin,   win_stb |-> $past(fin_stb))
  `CHK(a_idx_range,      idx < WIN_N)

  // ------------------------------------------------- 3. generacion de slots
  // muestra aceptada: slot un ciclo despues con el dato convertido
  // (conversion offset-binary -> signed escrita de forma ARITMETICA, distinta del
  // XOR del MSB del RTL, para que no sea "el RTL comparado consigo mismo")
  `CHK(a_accept_slot,  (adc_valid && tmr >= MIN_GAP) |=> (slot_stb && !slot_miss))
  `CHK(a_accept_data,  (adc_valid && tmr >= MIN_GAP) |=>
                       (int'(slot_data) == int'($past(adc_data)) - (1 << (DATA_W-1))))
  // pulso demasiado pronto: NO genera slot
  `CHK(a_dup_dropped,  (adc_valid && tmr < MIN_GAP) |=> !slot_stb)
  // sin muestra a tiempo: slot "missing"
  `CHK(a_timeout_miss, (!adc_valid && tmr == TIMEOUT) |=> (slot_stb && slot_miss))
  // no hay slots "de la nada": solo por muestra aceptada o por timeout
  `CHK(a_no_spurious,  slot_stb |-> ($past(adc_valid && tmr >= MIN_GAP) ||
                                     $past(!adc_valid && tmr == TIMEOUT)))
  `CHK(a_tmr_range,    tmr <= TIMEOUT)
  // dos slot_stb seguidos SOLO si el primero fue "missing" (timeout + muestra
  // tardia). Es la condicion que provocaba la carrera FIX-1. Nunca tres.
  `CHK(a_b2b_after_miss, (slot_stb && $past(slot_stb)) |-> $past(slot_miss))
  `CHK(a_no_triple,      !(slot_stb && $past(slot_stb) && $past(slot_stb, 2)))

  // --------------------------------------------------------------- 4. FSM
  `CHK(a_st_legal,   st != 2'd3)
  `CHK(a_wcnt_range, wcnt <= MAXC)
  `CHK(a_st_hold,    !slot_stb |=> $stable(st))
  `CHK(a_warm_lo,    (slot_stb && st == ST_WARMUP && f_lo) |=> (st == ST_WARMUP && wcnt == WARMUP_N))
  `CHK(a_warm_end,   (slot_stb && st == ST_WARMUP && !f_lo && wcnt == 0) |=> st == ST_RUN)
  `CHK(a_warm_cnt,   (slot_stb && st == ST_WARMUP && !f_lo && wcnt != 0) |=> (st == ST_WARMUP && wcnt == $past(wcnt) - 1))
  `CHK(a_run_fault,  (slot_stb && st == ST_RUN && hard_fault) |=> (st == ST_RECOV && wcnt == RECOV_N))
  `CHK(a_run_stay,   (slot_stb && st == ST_RUN && !hard_fault) |=> st == ST_RUN)
  `CHK(a_recov_rel,  (slot_stb && st == ST_RECOV && hard_fault) |=> (st == ST_RECOV && wcnt == RECOV_N))
  `CHK(a_recov_end,  (slot_stb && st == ST_RECOV && !hard_fault && wcnt == 0) |=> st == ST_RUN)
  `CHK(a_recov_cnt,  (slot_stb && st == ST_RECOV && !hard_fault && wcnt != 0) |=> (st == ST_RECOV && wcnt == $past(wcnt) - 1))

  // --------------------------------------------------- 5. contadores acotados
  `CHK(a_run_range,      run <= FLAT_N)
  `CHK(a_missrun_range,  miss_run <= MISS_MAX)

  // ---------------------------------- 6. un solo cierre de ventana por WIN_N slots
  // (comprobacion procedural: cuenta slots y cierres desde el reset)
  int unsigned n_slots, n_fin;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      n_slots <= 0;
      n_fin   <= 0;
    end else begin
      if (slot_stb) n_slots <= n_slots + 1;
      if (fin_stb) begin
        n_fin <= n_fin + 1;
        if (n_slots != (n_fin + 1) * WIN_N) fail("cierre_ventana_slot_count");
      end
    end
  end

  // ------------------- 7. periodo exacto de los slots "missing" consecutivos
  // Si el ADC esta parado, los slots missing deben salir cada PERIOD_CLKS ciclos
  // exactos (en la v1 salian cada PERIOD_CLKS+1: deriva de 1 ciclo por hueco).
  int unsigned gap_clks;
  logic        last_slot_was_miss;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      gap_clks           <= 0;
      last_slot_was_miss <= 1'b0;
    end else begin
      gap_clks <= slot_stb ? 1 : gap_clks + 1;
      if (slot_stb) begin
        if (slot_miss && last_slot_was_miss && gap_clks != PERIOD_CLKS) fail("a_miss_spacing");
        last_slot_was_miss <= slot_miss;
      end
    end
  end

  // ------------------------------------------------------------ cobertura
  // `cover property`: demuestra que el escenario ocurrio (una asercion que
  // nunca se activa "pasa" sin haber comprobado nada: vacuidad).
  c_b2b_slots:   cover property (@(posedge clk) disable iff (!rst_n) slot_stb && $past(slot_stb));
  c_interp_win:  cover property (@(posedge clk) disable iff (!rst_n) win_stb && win_interp);
  c_valid_win:   cover property (@(posedge clk) disable iff (!rst_n) win_stb && win_valid && !win_interp);
  c_recov_to_run:cover property (@(posedge clk) disable iff (!rst_n) slot_stb && st == ST_RECOV && !hard_fault && wcnt == 0);
  c_dup_drop:    cover property (@(posedge clk) disable iff (!rst_n) adc_valid && tmr < MIN_GAP);
  c_timeout:     cover property (@(posedge clk) disable iff (!rst_n) !adc_valid && tmr == TIMEOUT);

  // el checker NO comprueba nada de adc_leadoff por si solo (lo hace el
  // scoreboard); se referencia para evitar avisos de lint
  logic unused_ok;
  assign unused_ok = &{1'b0, adc_leadoff};

  final $display("[SVA] violaciones de aserciones: %0d", errors);
endmodule
