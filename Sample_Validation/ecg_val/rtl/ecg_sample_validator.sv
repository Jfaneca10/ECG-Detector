`timescale 1ns/1ps
// ============================================================================
// ecg_sample_validator.sv  --  Bloque 1: validacion de muestras y ventana (v2)
// ============================================================================
// 1 canal, ADC de DATA_W bits (12), ventanas NO solapadas de WIN_N muestras.
//
// CONTRATO DE INTERFAZ (lo que el testbench verifica)
//   * adc_valid : pulso de 1 ciclo, YA sincronizado a clk. Si el ADC lo mantiene
//                 varios ciclos, el 2.o ciclo se interpreta como "duplicado".
//   * adc_data  : offset binary (0..2^DATA_W-1); se muestrea SOLO con adc_valid.
//   * adc_leadoff: nivel (electrodo suelto), sincronizado. Se muestrea junto con
//                 cada muestra y tambien en cada "slot perdido".
//   * Slot      : cada PERIOD_CLKS el bloque genera un slot = muestra real o
//                 "missing". Nunca se borra un slot: el hueco temporal se conserva.
//   * Tiempos (medidos en flancos de clk desde la ultima muestra ACEPTADA, dt):
//        dt <= MIN_GAP                  -> duplicado (se descarta, marca C_DUP)
//        MIN_GAP < dt <= TIMEOUT+1      -> muestra aceptada
//        dt == TIMEOUT+1 sin adc_valid  -> slot "missing" y se re-arma 1 periodo
//     (los +1 son un efecto de registrar el contador; es inocuo, pero esta
//      fijado por los tests de frontera.)
//   * Ventana   : win_stb (1 ciclo) cuando hay WIN_N slots nuevos.
//        win_valid  = ventana utilizable (sin flags y, si habia huecos, todos
//                     interpolables).
//        win_interp = win_valid con algun hueco reparado.
//        win_data   = SOLO significativo si win_valid = 1 (si no, es "don't care").
//   * Regla de interpolacion (peticion del usuario): un hueco AISLADO e INTERIOR
//     se interpola; se descarta la ventana si hay dos huecos consecutivos, mas de
//     MAX_INTERP huecos, o un hueco en la primera/ultima posicion (no hay vecino).
//
// CAMBIOS RESPECTO A LA v1 ([FIX-n] marcado en el codigo)
//   FIX-1  Carrera al cerrar ventana: con un slot "missing" seguido, en el ciclo
//          siguiente, de una muestra tardia (dos slot_stb seguidos), el borrado
//          de miss_mask/cause_acc/bad_cnt machacaba las del 1.er slot de la
//          ventana nueva (se perdian flags y contador, y una ventana podia salir
//          valida con una muestra marcada como WARMUP).
//   FIX-2  MISS_FAULT: el comentario decia "N huecos seguidos" pero el codigo
//          exigia N+1 (> en vez de >=).
//   FIX-3  Tras el reset no existe "muestra previa": prev_miss arranca en 1 para
//          no calcular salto/flat contra un 0 inventado.
//   FIX-4  FLAT_N 8 -> 50 (200 ms): 8 muestras iguales (32 ms) pueden aparecer
//          en una isoelectrica limpia y darian falsos positivos.
//   FIX-5  Avisos de lint (anchos de SAT_HI/SAT_LO, bit sin usar de isum).
//   FIX-6  Comprobacion de parametros en elaboracion.
//   FIX-7  Los slots "missing" consecutivos salian cada PERIOD_CLKS+1 ciclos (1 ciclo
//          de deriva por hueco, porque tmr se recargaba un ciclo corto). Cosmetico,
//          pero ahora el periodo es exacto y el timing es verificable.
// ============================================================================
package ecg_val_pkg;
  localparam int CAUSE_W   = 7;
  localparam int C_SAT     = 0;  // saturacion / cerca del rail
  localparam int C_LEADOFF = 1;  // electrodo suelto
  localparam int C_GAP     = 2;  // hueco no interpolable
  localparam int C_FLAT    = 3;  // senal congelada
  localparam int C_SPIKE   = 4;  // salto brusco
  localparam int C_WARMUP  = 5;  // arranque / recuperacion
  localparam int C_DUP     = 6;  // muestra duplicada / demasiado pronto
endpackage

module ecg_sample_validator
  import ecg_val_pkg::*;
#(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int PERIOD_CLKS = 40000, // clk_hz / fs  (ej. 10 MHz / 250 Hz)
  parameter int SAT_MARGIN  = 8,     // codigos de margen respecto al rail
  parameter int SPIKE_TH    = 1024,  // |x[n]-x[n-1]| maximo (codigos)  REVISAR
  parameter int FLAT_N      = 50,    // muestras identicas para flatline  [FIX-4]
  parameter int WARMUP_N    = 750,   // muestras en arranque (~3 s a 250 Hz)
  parameter int RECOV_N     = 125,   // muestras tras un fallo duro (~0.5 s)
  parameter int MAX_INTERP  = 2,     // max. muestras interpolables por ventana
  parameter int MISS_FAULT  = 4      // huecos SEGUIDOS => ADC parado     [FIX-2]
)(
  input  logic                      clk,
  input  logic                      rst_n,
  // Entrada ADC
  input  logic                      adc_valid,
  input  logic [DATA_W-1:0]         adc_data,     // offset binary
  input  logic                      adc_leadoff,
  // Salida de ventana
  output logic                      win_stb,      // pulso: ventana lista
  output logic signed [DATA_W-1:0]  win_data [WIN_N],
  output logic                      win_valid,
  output logic                      win_interp,   // se interpolo alguna muestra
  output logic [$clog2(WIN_N+1)-1:0] win_nbad,    // muestras con algun flag
  output logic [CAUSE_W-1:0]        win_cause
);

  // --------------------------------------------------------------------------
  // [FIX-6] Comprobacion de parametros (error de elaboracion)
  // --------------------------------------------------------------------------
  if (WIN_N < 3) begin : g_chk_win
    $error("WIN_N debe ser >= 3");
  end
  if (PERIOD_CLKS < 4) begin : g_chk_period
    $error("PERIOD_CLKS debe ser >= 4");
  end
  if (FLAT_N < 2) begin : g_chk_flat
    $error("FLAT_N debe ser >= 2");
  end
  if (MISS_FAULT < 2) begin : g_chk_missf
    $error("MISS_FAULT debe ser >= 2");
  end
  if (RECOV_N < 1 || WARMUP_N < 1) begin : g_chk_cnt
    $error("WARMUP_N y RECOV_N deben ser >= 1");
  end
  if (SAT_MARGIN < 0 || SAT_MARGIN >= 2**(DATA_W-2)) begin : g_chk_sat
    $error("SAT_MARGIN fuera de rango");
  end

  // --------------------------------------------------------------------------
  // Constantes derivadas
  // --------------------------------------------------------------------------
  localparam int TIMEOUT = PERIOD_CLKS + PERIOD_CLKS/2;  // 1.5 periodos
  localparam int MIN_GAP = PERIOD_CLKS/2;                // 0.5 periodos
  localparam int TW = $clog2(TIMEOUT+1);
  localparam int IW = $clog2(WIN_N);
  localparam int BW = $clog2(WIN_N+1);
  localparam int RW = $clog2(FLAT_N+1);
  localparam int MW = $clog2(MISS_FAULT+1);
  localparam int CW = $clog2(((WARMUP_N > RECOV_N) ? WARMUP_N : RECOV_N) + 1);

  // El ADC suele saturar un poco antes del rail: se anade SAT_MARGIN.   [FIX-5]
  localparam logic signed [DATA_W-1:0] SAT_HI = DATA_W'( (2**(DATA_W-1)-1) - SAT_MARGIN);
  localparam logic signed [DATA_W-1:0] SAT_LO = DATA_W'(-(2**(DATA_W-1))   + SAT_MARGIN);

  // --------------------------------------------------------------------------
  // Etapa 1: captura, normalizacion y generacion de "slots"
  //   Cada PERIOD_CLKS sale un slot: muestra real o slot "missing".
  // --------------------------------------------------------------------------
  // offset binary -> complemento a 2 (invertir el MSB)
  //Se hace para pasar de 0 a 4096 a -2048 a 2047
  wire signed [DATA_W-1:0] adc_s = {~adc_data[DATA_W-1], adc_data[DATA_W-2:0]};

  logic [TW-1:0]            tmr;
  logic                     slot_stb, slot_miss, slot_lo, slot_dup, dup_pend;
  logic signed [DATA_W-1:0] slot_data;   // en slot missing conserva el ultimo

  // Reset asincrono (asercion async, la desasercion debe llegar sincronizada).
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tmr       <= TW'(MIN_GAP);
      slot_stb  <= 1'b0;
      slot_miss <= 1'b0;
      slot_lo   <= 1'b0;
      slot_dup  <= 1'b0;
      dup_pend  <= 1'b0;
      slot_data <= '0;
    end else begin
      slot_stb <= 1'b0;
      tmr      <= tmr + 1'b1;
      if (adc_valid) begin
        //Si llega una muestra valida en la mitad del periodo 1/2*250Hz Se descarta la muestra
        if (tmr < TW'(MIN_GAP)) begin
          dup_pend <= 1'b1;               // demasiado pronto: se descarta
        end else begin
          slot_stb  <= 1'b1;
          slot_miss <= 1'b0;
          slot_data <= adc_s;
          slot_lo   <= adc_leadoff;       // electrodo suelto en esta muestra
          slot_dup  <= dup_pend;          // duplicado pendiente de avisar
          dup_pend  <= 1'b0;
          tmr       <= '0;
        end
      end else if (tmr == TW'(TIMEOUT)) begin
        slot_stb  <= 1'b1;
        slot_miss <= 1'b1;                // muestra perdida
        slot_lo   <= adc_leadoff;
        slot_dup  <= dup_pend;
        dup_pend  <= 1'b0;
        //Se hace para conseguir un sistema estable si se pasa se le resta el periodo para que tenga teimpo a recuperarse
        tmr       <= TW'(TIMEOUT - PERIOD_CLKS + 1); // proximo slot en 1 periodo EXACTO [FIX-7]
      end
    end
  end

  // Etapa 2: checks por slot (combinacional)
  typedef enum logic [1:0] {ST_WARMUP, ST_RUN, ST_RECOV} st_t;
  st_t                      st;
  logic [CW-1:0]            wcnt;
  logic signed [DATA_W-1:0] prev_data;
  logic                     prev_miss;      // 1 = el slot previo no tiene muestra real
  logic [RW-1:0]            run, run_n;
  logic [MW-1:0]            miss_run, miss_run_n;

  logic signed [DATA_W:0]   diff;
  logic        [DATA_W:0]   absdiff;
  logic f_sat, f_lo, f_spike, f_flat, f_warm, f_stall, same, hard_fault;
  logic [CAUSE_W-1:0] slot_cause;

  always_comb begin
    //Mira la diferencia entre el slot obtenido previo y el actual
    diff    = (DATA_W+1)'(slot_data) - (DATA_W+1)'(prev_data);
    absdiff = diff[DATA_W] ? -diff : diff;

    f_sat   = !slot_miss && (slot_data >= SAT_HI || slot_data <= SAT_LO);
    f_lo    = slot_lo;
    f_spike = !slot_miss && !prev_miss && (absdiff > (DATA_W+1)'(SPIKE_TH));

    same    = !slot_miss && !prev_miss && (slot_data == prev_data);
    if (slot_miss)  run_n = run;
    else if (same)  run_n = (run == RW'(FLAT_N)) ? run : run + 1'b1;
    else            run_n = '0;
    f_flat  = !slot_miss && (run_n >= RW'(FLAT_N-1));

    // huecos consecutivos (satura en MISS_FAULT)                          [FIX-2]
    miss_run_n = !slot_miss ? '0 :
                 (miss_run == MW'(MISS_FAULT)) ? miss_run : miss_run + 1'b1;
    f_stall = (miss_run_n >= MW'(MISS_FAULT));

    f_warm  = (st != ST_RUN);
    // fallo duro: electrodo suelto, saturacion o ADC parado
    hard_fault = f_sat | f_lo | f_stall;

    slot_cause = '0;
    slot_cause[C_SAT]     = f_sat;
    slot_cause[C_LEADOFF] = f_lo;
    slot_cause[C_FLAT]    = f_flat;
    slot_cause[C_SPIKE]   = f_spike;
    slot_cause[C_WARMUP]  = f_warm;
    slot_cause[C_DUP]     = slot_dup;
  end

  // --------------------------------------------------------------------------
  // Etapa 3: FSM de estabilizacion + acumulacion de ventana
  // --------------------------------------------------------------------------
  logic signed [DATA_W-1:0] wbuf [WIN_N];
  logic [WIN_N-1:0]         miss_mask, miss_mask_nxt;
  logic [CAUSE_W-1:0]       cause_acc, cause_nxt;
  logic [BW-1:0]            bad_cnt, bad_nxt;
  logic [IW-1:0]            idx;
  logic                     fin_stb;

  // [FIX-1] Valores siguientes de los acumuladores. Si en este ciclo se cierra la
  // ventana (fin_stb) la nueva parte de cero, PERO el slot que llegue en este
  // mismo ciclo (slot_stb) ya cuenta para la ventana nueva.
  always_comb begin
    miss_mask_nxt = fin_stb ? '0 : miss_mask;
    cause_nxt     = fin_stb ? '0 : cause_acc;
    bad_nxt       = fin_stb ? '0 : bad_cnt;
    if (slot_stb) begin
      miss_mask_nxt[idx] = slot_miss;
      cause_nxt          = cause_nxt | slot_cause;
      if (slot_miss || (slot_cause != '0)) bad_nxt = bad_nxt + 1'b1;
    end
  end

  // Evaluacion de la ventana (combinacional sobre los registros acumulados)
  logic [BW-1:0] n_miss;
  logic          interp_ok;
  logic signed [DATA_W-1:0] idata [WIN_N];
  logic signed [DATA_W:0]   isum;

  always_comb begin
    n_miss    = BW'($countones(miss_mask));
    // sin huecos en los extremos (no hay vecino) ni huecos seguidos
    interp_ok = (n_miss <= BW'(MAX_INTERP))
                && !miss_mask[0] && !miss_mask[WIN_N-1]
                && ((miss_mask & (miss_mask >> 1)) == '0);

    for (int i = 0; i < WIN_N; i++) idata[i] = wbuf[i];
    isum = '0;
    // Interpolacion lineal (punto medio, redondeo hacia -inf) solo en interiores
    for (int i = 1; i < WIN_N-1; i++) begin
      if (miss_mask[i]) begin
        isum     = (DATA_W+1)'(wbuf[i-1]) + (DATA_W+1)'(wbuf[i+1]);
        idata[i] = DATA_W'(isum >>> 1);
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st        <= ST_WARMUP;
      wcnt      <= CW'(WARMUP_N);
      prev_data <= '0;
      prev_miss <= 1'b1;                  // [FIX-3] aun no hay muestra previa
      run       <= '0;
      miss_run  <= '0;
      miss_mask <= '0;
      cause_acc <= '0;
      bad_cnt   <= '0;
      idx       <= '0;
      fin_stb   <= 1'b0;
      win_stb   <= 1'b0;
      win_valid <= 1'b0;
      win_interp<= 1'b0;
      win_nbad  <= '0;
      win_cause <= '0;
      for (int i = 0; i < WIN_N; i++) begin
        wbuf[i]     <= '0;
        win_data[i] <= '0;
      end
    end else begin
      fin_stb <= 1'b0;
      win_stb <= 1'b0;

      miss_mask <= miss_mask_nxt;          // [FIX-1]
      cause_acc <= cause_nxt;
      bad_cnt   <= bad_nxt;

      // ha llegado un slot (muestra real o missing)
      if (slot_stb) begin
        case (st)
          ST_WARMUP: begin
            if (f_lo)            wcnt <= CW'(WARMUP_N);
            else if (wcnt == '0) st   <= ST_RUN;
            else                 wcnt <= wcnt - 1'b1;
          end
          ST_RUN: begin
            if (hard_fault) begin
              st   <= ST_RECOV;
              wcnt <= CW'(RECOV_N);
            end
          end
          ST_RECOV: begin
            if (hard_fault)      wcnt <= CW'(RECOV_N);
            else if (wcnt == '0) st   <= ST_RUN;
            else                 wcnt <= wcnt - 1'b1;
          end
          default: st <= ST_WARMUP;        // estado ilegal: reiniciar
        endcase

        run       <= run_n;
        miss_run  <= miss_run_n;
        prev_miss <= slot_miss;
        if (!slot_miss) prev_data <= slot_data;

        wbuf[idx] <= slot_data;
        if (idx == IW'(WIN_N-1)) begin
          idx     <= '0;
          fin_stb <= 1'b1;
        end else begin
          idx <= idx + 1'b1;
        end
      end

      // ---- Cierre de ventana (ciclo siguiente al ultimo slot) --------------
      if (fin_stb) begin
        win_stb    <= 1'b1;
        win_valid  <= (cause_acc == '0) && (n_miss == '0 || interp_ok);
        win_interp <= (cause_acc == '0) && (n_miss != '0) && interp_ok;
        win_nbad   <= bad_cnt;
        win_cause  <= cause_acc | ((n_miss != '0 && !interp_ok) ? CAUSE_W'(1 << C_GAP) : '0);
        for (int i = 0; i < WIN_N; i++) win_data[i] <= idata[i];
      end
    end
  end

endmodule
