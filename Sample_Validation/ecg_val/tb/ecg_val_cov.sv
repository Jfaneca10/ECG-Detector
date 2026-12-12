`timescale 1ns/1ps
// ============================================================================
// ecg_val_cov.sv -- Cobertura FUNCIONAL del validador de muestras
// ============================================================================
// COBERTURA DE CODIGO vs FUNCIONAL
//   * Codigo (linea/rama/toggle): la mide el simulador sola; dice que lineas del
//     RTL se ejecutaron. NO dice si se probaron las situaciones interesantes
//     (p.ej. "un hueco en CADA posicion", "saturacion en el codigo exacto").
//   * Funcional: la escribe el verificador a partir de la ESPECIFICACION. Cada
//     "bin" es un escenario que hay que haber visto al menos una vez.
//
// Este monitor OBSERVA al DUT (puertos + senales internas por bind), no mira lo
// que el generador de estimulo "quiso" hacer: la cobertura debe medir lo que el
// DUT vivio, no lo que el test creyo hacer.
//
// Implementacion: bins con contadores en un array asociativo (funciona en
// cualquier simulador, incluido Verilator 5.020 que no soporta `covergroup`).
// Al final, la seccion `ifdef USE_COVERGROUPS` trae la misma idea escrita con
// covergroups reales (Questa/VCS/Xcelium/xsim). Esa version NO se ha podido
// ejecutar aqui: solo se comprobo que compila.
// ============================================================================
module ecg_val_cov
  import ecg_val_pkg::*;
#(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int PERIOD_CLKS = 40000,
  parameter int SAT_MARGIN  = 8,
  parameter int SPIKE_TH    = 1024,
  parameter int FLAT_N      = 50,
  parameter int WARMUP_N    = 750,
  parameter int RECOV_N     = 125,
  parameter int MAX_INTERP  = 2,
  parameter int MISS_FAULT  = 4
)(
  input logic                       clk,
  input logic                       rst_n,
  input logic                       adc_valid,
  input logic                       win_stb,
  input logic                       win_valid,
  input logic                       win_interp,
  input logic [$clog2(WIN_N+1)-1:0] win_nbad,
  input logic [CAUSE_W-1:0]         win_cause,
  // internas
  input logic                       slot_stb,
  input logic                       slot_miss,
  input logic                       slot_lo,
  input logic                       slot_dup,
  input logic                       dup_pend,
  input logic signed [DATA_W-1:0]   slot_data,
  input logic [$clog2(PERIOD_CLKS + PERIOD_CLKS/2 + 1)-1:0] tmr,
  input logic [1:0]                 st,
  input logic [$clog2(((WARMUP_N > RECOV_N) ? WARMUP_N : RECOV_N) + 1)-1:0] wcnt,
  input logic [$clog2(WIN_N)-1:0]   idx,
  input logic                       fin_stb,
  input logic                       f_sat,
  input logic                       f_lo,
  input logic                       f_spike,
  input logic                       f_flat,
  input logic                       f_warm,
  input logic                       f_stall,
  input logic                       hard_fault,
  input logic                       prev_miss,
  input logic signed [DATA_W:0]     diff,
  input logic        [DATA_W:0]     absdiff,
  input logic [$clog2(FLAT_N+1)-1:0]       run,
  input logic [$clog2(FLAT_N+1)-1:0]       run_n,
  input logic [$clog2(MISS_FAULT+2)-1:0]   miss_run,
  input logic [$clog2(MISS_FAULT+2)-1:0]   miss_run_n,
  input logic [WIN_N-1:0]           miss_mask,
  input logic [$clog2(WIN_N+1)-1:0] n_miss,
  input logic                       interp_ok,
  input logic [CAUSE_W-1:0]         cause_acc,
  input logic signed [DATA_W-1:0]   wbuf [WIN_N]
);

  localparam int TIMEOUT  = PERIOD_CLKS + PERIOD_CLKS/2;
  localparam int MIN_GAP  = PERIOD_CLKS/2;
  localparam int SAT_HI_I = (1 << (DATA_W-1)) - 1 - SAT_MARGIN;
  localparam int SAT_LO_I = -(1 << (DATA_W-1)) + SAT_MARGIN;
  localparam int ST_WARMUP = 0, ST_RUN = 1, ST_RECOV = 2;

  // ------------------------------------------------------------ infraestructura
  int          cov [string];
  string       names [$];
  bit          warned_unknown = 0;

  function automatic void decl(input string n);
    cov[n] = 0;
    names.push_back(n);
  endfunction

  function automatic void hit(input string n);
    if (!cov.exists(n)) begin
      if (!warned_unknown) $display("[COV] bin no declarado: %s", n);
      warned_unknown = 1;
    end else cov[n] = cov[n] + 1;
  endfunction

  // ------------------------------------------------------------ declaracion de bins
  initial begin
    // -- tipo de slot y flags
    decl("slot.normal");  decl("slot.miss");
    decl("flag.sat_hi");  decl("flag.sat_lo");  decl("flag.leadoff");  decl("flag.flat");
    decl("flag.spike");   decl("flag.warm");    decl("flag.dup");      decl("flag.stall");
    decl("flag.leadoff_on_miss");  decl("flag.dup_on_miss");  decl("flag.multi");
    // -- fronteras de saturacion (valor exacto en el umbral y uno antes)
    decl("sat.hi_edge_flagged");  decl("sat.hi_edge_below_ok");
    decl("sat.lo_edge_flagged");  decl("sat.lo_edge_above_ok");
    decl("sat.code_max");         decl("sat.code_min");
    // -- fronteras del spike
    decl("spike.eq_th_not_flagged");  decl("spike.th_plus1_flagged");
    decl("spike.pos");  decl("spike.neg");  decl("spike.after_miss_not_flagged");
    // -- flatline
    decl("flat.below_th_not_flagged");  decl("flat.first_flagged");
    decl("flat.saturated");             decl("flat.reset_by_miss");
    // -- FSM: estado x evento
    decl("fsm.warm.count");  decl("fsm.warm.lo_reload");  decl("fsm.warm.end");
    decl("fsm.run.clean");   decl("fsm.run.fault_sat");   decl("fsm.run.fault_lo");  decl("fsm.run.fault_stall");
    decl("fsm.recov.count"); decl("fsm.recov.reload_sat"); decl("fsm.recov.reload_lo");
    decl("fsm.recov.reload_stall");  decl("fsm.recov.end");
    decl("tr.warm_to_run");  decl("tr.run_to_recov");  decl("tr.recov_to_run");
    // -- huecos consecutivos / ADC parado
    decl("stall.below_th");  decl("stall.reaches_th");  decl("stall.saturated");
    // -- temporizacion (fronteras exactas del contador)
    decl("tim.dup_at_tmr0");          decl("tim.dup_edge_MIN_GAP-1");
    decl("tim.accept_edge_MIN_GAP");  decl("tim.accept_nominal");
    decl("tim.accept_last_ontime");   decl("tim.timeout_miss");
    decl("tim.b2b_late_sample");      decl("tim.second_early_pulse");
    decl("tim.dup_flag_on_slot");
    // -- ventanas
    decl("win.valid_clean");  decl("win.valid_interp_1");  decl("win.valid_interp_2");
    decl("win.invalid");      decl("win.first_after_reset");
    decl("win.gap.consecutive");  decl("win.gap.too_many");  decl("win.gap.first_pos");
    decl("win.gap.last_pos");     decl("win.gap.all_missing");
    for (int k = 0; k < CAUSE_W; k++) decl($sformatf("win.cause_has[%0d]", k));
    for (int k = 0; k < CAUSE_W; k++) decl($sformatf("win.cause_only[%0d]", k));
    for (int p = 0; p < WIN_N; p++)   decl($sformatf("win.single_miss_pos[%0d]", p));
    for (int n = 0; n <= WIN_N; n++)  decl($sformatf("win.n_miss[%0d]", n));
    for (int n = 0; n <= WIN_N; n++)  decl($sformatf("win.nbad[%0d]", n));
    decl("interp.sum_odd_pos");   decl("interp.sum_odd_neg");
    decl("interp.sum_even_pos");  decl("interp.sum_even_neg");
    // -- 1.a muestra tras el reset muy lejos del punto medio (no hay muestra previa)
    decl("first.far_from_mid_after_reset");
    // -- reset asincrono en cada fase
    decl("rst.in_warmup");  decl("rst.in_run");  decl("rst.in_recov");  decl("rst.mid_window");
    decl("rst.at_fin_stb"); decl("rst.at_slot_stb");  decl("rst.with_dup_pending");  decl("rst.with_adc_valid");
  end

  // ------------------------------------------------------------ muestreo
  logic [1:0]            st_q;
  logic                  slot_miss_q;
  logic                  have_hist;      // ya hubo algun slot desde el reset
  logic                  first_win;      // aun no ha salido ventana desde el reset
  logic [WIN_N-1:0]      mask_q;
  logic [$clog2(WIN_N+1)-1:0] nmiss_q;
  logic                  ok_q;

  int sumv;
  int nflags;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q        <= 2'd0;
      slot_miss_q <= 1'b0;
      have_hist   <= 1'b0;
      first_win   <= 1'b1;
      mask_q      <= '0;
      nmiss_q     <= '0;
      ok_q        <= 1'b0;
    end else begin
      st_q <= st;

      // ---- transiciones de la FSM
      if (st_q == ST_WARMUP && st == ST_RUN)   hit("tr.warm_to_run");
      if (st_q == ST_RUN    && st == ST_RECOV) hit("tr.run_to_recov");
      if (st_q == ST_RECOV  && st == ST_RUN)   hit("tr.recov_to_run");

      // ---- temporizacion (cada ciclo)
      if (adc_valid && tmr == 0)                              hit("tim.dup_at_tmr0");
      if (adc_valid && tmr == (MIN_GAP - 1))                  hit("tim.dup_edge_MIN_GAP-1");
      if (adc_valid && tmr == MIN_GAP)                        hit("tim.accept_edge_MIN_GAP");
      if (adc_valid && tmr == (PERIOD_CLKS - 1))              hit("tim.accept_nominal");
      if (adc_valid && tmr == TIMEOUT)                        hit("tim.accept_last_ontime");
      if (!adc_valid && tmr == TIMEOUT)                       hit("tim.timeout_miss");
      if (adc_valid && tmr >= MIN_GAP && slot_stb && slot_miss) hit("tim.b2b_late_sample");
      if (adc_valid && tmr < MIN_GAP && dup_pend)             hit("tim.second_early_pulse");

      // ---- por slot
      if (slot_stb) begin
        if (!have_hist && !slot_miss && (int'(slot_data) > SPIKE_TH || int'(slot_data) < -SPIKE_TH)) hit("first.far_from_mid_after_reset");
        have_hist   <= 1'b1;
        slot_miss_q <= slot_miss;
        hit(slot_miss ? "slot.miss" : "slot.normal");

        if (f_sat && int'(slot_data) >= SAT_HI_I) hit("flag.sat_hi");
        if (f_sat && int'(slot_data) <= SAT_LO_I) hit("flag.sat_lo");
        if (f_lo)    hit("flag.leadoff");
        if (f_flat)  hit("flag.flat");
        if (f_spike) hit("flag.spike");
        if (f_warm)  hit("flag.warm");
        if (slot_dup) begin hit("flag.dup"); hit("tim.dup_flag_on_slot"); end
        if (f_stall) hit("flag.stall");
        if (slot_miss && f_lo)    hit("flag.leadoff_on_miss");
        if (slot_miss && slot_dup) hit("flag.dup_on_miss");
        nflags = int'(f_sat) + int'(f_lo) + int'(f_flat) + int'(f_spike) + int'(slot_dup);
        if (nflags >= 2) hit("flag.multi");

        if (!slot_miss) begin
          if (int'(slot_data) == SAT_HI_I && f_sat)            hit("sat.hi_edge_flagged");
          if (int'(slot_data) == SAT_HI_I - 1 && !f_sat)       hit("sat.hi_edge_below_ok");
          if (int'(slot_data) == SAT_LO_I && f_sat)            hit("sat.lo_edge_flagged");
          if (int'(slot_data) == SAT_LO_I + 1 && !f_sat)       hit("sat.lo_edge_above_ok");
          if (int'(slot_data) == (1 << (DATA_W-1)) - 1)        hit("sat.code_max");
          if (int'(slot_data) == -(1 << (DATA_W-1)))           hit("sat.code_min");

          if (!prev_miss && int'(absdiff) == SPIKE_TH && !f_spike)    hit("spike.eq_th_not_flagged");
          if (!prev_miss && int'(absdiff) == SPIKE_TH + 1 && f_spike) hit("spike.th_plus1_flagged");
          if (f_spike && !diff[DATA_W]) hit("spike.pos");
          if (f_spike &&  diff[DATA_W]) hit("spike.neg");
          if (have_hist && slot_miss_q && prev_miss && int'(absdiff) > SPIKE_TH && !f_spike) hit("spike.after_miss_not_flagged");

          if (!prev_miss && int'(run_n) == FLAT_N - 2 && int'(run) == FLAT_N - 3 && !f_flat) hit("flat.below_th_not_flagged");
          if (f_flat && int'(run_n) == FLAT_N - 1) hit("flat.first_flagged");
          if (f_flat && int'(run) == FLAT_N)       hit("flat.saturated");
        end else begin
          if (run != 0) hit("flat.reset_by_miss");
        end

        // FSM: estado x evento (lo que ve el DUT en este slot)
        case (st)
          ST_WARMUP: begin
            if (f_lo)            hit("fsm.warm.lo_reload");
            else if (wcnt == 0)  hit("fsm.warm.end");
            else                 hit("fsm.warm.count");
          end
          ST_RUN: begin
            if (!hard_fault) hit("fsm.run.clean");
            if (f_sat)       hit("fsm.run.fault_sat");
            if (f_lo)        hit("fsm.run.fault_lo");
            if (f_stall)     hit("fsm.run.fault_stall");
          end
          ST_RECOV: begin
            if (hard_fault) begin
              if (f_sat)   hit("fsm.recov.reload_sat");
              if (f_lo)    hit("fsm.recov.reload_lo");
              if (f_stall) hit("fsm.recov.reload_stall");
            end else if (wcnt == 0) hit("fsm.recov.end");
            else                    hit("fsm.recov.count");
          end
          default: ;
        endcase

        if (slot_miss) begin
          if (int'(miss_run_n) == MISS_FAULT - 1)                         hit("stall.below_th");
          if (int'(miss_run_n) == MISS_FAULT && int'(miss_run) == MISS_FAULT - 1) hit("stall.reaches_th");
          if (int'(miss_run) == MISS_FAULT)                               hit("stall.saturated");
        end
      end

      // ---- cierre de ventana: se capturan mascara y recuento (se limpian despues)
      if (fin_stb) begin
        mask_q  <= miss_mask;
        nmiss_q <= n_miss;
        ok_q    <= interp_ok;
        hit($sformatf("win.n_miss[%0d]", n_miss));
        // aritmetica de la interpolacion: signo y paridad de la suma de vecinos
        if (cause_acc == '0 && n_miss != 0 && interp_ok) begin
          for (int i = 1; i < WIN_N-1; i++) begin
            if (miss_mask[i]) begin
              sumv = int'(wbuf[i-1]) + int'(wbuf[i+1]);
              if (sumv % 2 != 0 && sumv > 0)  hit("interp.sum_odd_pos");
              if (sumv % 2 != 0 && sumv < 0)  hit("interp.sum_odd_neg");
              if (sumv % 2 == 0 && sumv >= 0) hit("interp.sum_even_pos");
              if (sumv % 2 == 0 && sumv < 0)  hit("interp.sum_even_neg");
            end
          end
        end
      end

      // ---- ventana publicada
      if (win_stb) begin
        if (first_win) hit("win.first_after_reset");
        first_win <= 1'b0;
        if (win_valid && !win_interp) hit("win.valid_clean");
        if (win_valid &&  win_interp) hit(nmiss_q == 1 ? "win.valid_interp_1" : "win.valid_interp_2");
        if (!win_valid) hit("win.invalid");
        for (int k = 0; k < CAUSE_W; k++) begin
          if (win_cause[k]) hit($sformatf("win.cause_has[%0d]", k));
          if (win_cause == (CAUSE_W'(1) << k)) hit($sformatf("win.cause_only[%0d]", k));
        end
        hit($sformatf("win.nbad[%0d]", win_nbad));
        if (nmiss_q == 1) for (int p = 0; p < WIN_N; p++) if (mask_q[p]) hit($sformatf("win.single_miss_pos[%0d]", p));
        if (win_cause[C_GAP]) begin
          if ((mask_q & (mask_q >> 1)) != '0)         hit("win.gap.consecutive");
          else if (int'(nmiss_q) > MAX_INTERP)        hit("win.gap.too_many");
          if (mask_q[0])                              hit("win.gap.first_pos");
          if (mask_q[WIN_N-1])                        hit("win.gap.last_pos");
          if (mask_q == '1)                           hit("win.gap.all_missing");
        end
      end
    end
  end

  // ---- reset asincrono: en que fase estaba el DUT cuando se pulso
  // (se lee en el flanco de bajada de rst_n, antes de que el reset se propague)
  always @(negedge rst_n) begin
    if (st == ST_WARMUP) hit("rst.in_warmup");
    if (st == ST_RUN)    hit("rst.in_run");
    if (st == ST_RECOV)  hit("rst.in_recov");
    if (idx != 0)        hit("rst.mid_window");
    if (fin_stb)         hit("rst.at_fin_stb");
    if (slot_stb)        hit("rst.at_slot_stb");
    if (dup_pend)        hit("rst.with_dup_pending");
    if (adc_valid)       hit("rst.with_adc_valid");
  end

  // ------------------------------------------------------------ informe
  final begin
    int total, hits;
    string cat;
    total = 0;  hits = 0;
    $display("");
    $display("==================== COBERTURA FUNCIONAL ====================");
    foreach (names[i]) begin
      total++;
      if (cov[names[i]] > 0) hits++;
    end
    // por categoria (prefijo antes del primer '.')
    begin
      string cats [$];
      int    ct [string];
      int    ch [string];
      foreach (names[i]) begin
        cat = names[i].substr(0, names[i].len() - 1);
        for (int j = 0; j < names[i].len(); j++) if (names[i].getc(j) == ".") begin cat = names[i].substr(0, j - 1); break; end
        if (!ct.exists(cat)) begin ct[cat] = 0; ch[cat] = 0; cats.push_back(cat); end
        ct[cat]++;
        if (cov[names[i]] > 0) ch[cat]++;
      end
      foreach (cats[i]) $display("  %-8s %3d / %3d bins", cats[i], ch[cats[i]], ct[cats[i]]);
    end
    $display("  --------------------------------");
    $display("  TOTAL    %3d / %3d bins  =  %0.1f %%", hits, total, 100.0 * hits / total);
    if (hits != total) begin
      $display("  Bins SIN cubrir:");
      foreach (names[i]) if (cov[names[i]] == 0) $display("     - %s", names[i]);
    end
    $display("=============================================================");
    // volcado maquina-legible para el script de resumen
    foreach (names[i]) $display("COVBIN %0d %s", cov[names[i]], names[i]);
  end

`ifdef USE_COVERGROUPS
  // ==========================================================================
  // Version con COVERGROUPS reales (no se ejecuto en este entorno).
  // Los mismos escenarios, expresados como coverpoints/bins/crosses.
  // ==========================================================================
  logic [2:0] fsm_ev;   // 0 count,1 reload/lo,2 fault_sat,3 fault_lo,4 fault_stall,5 end,6 clean
  always_comb begin
    fsm_ev = 3'd0;
    if (st == ST_WARMUP) fsm_ev = f_lo ? 3'd1 : (wcnt == 0) ? 3'd5 : 3'd0;
    else if (st == ST_RUN) fsm_ev = f_sat ? 3'd2 : f_lo ? 3'd3 : f_stall ? 3'd4 : 3'd6;
    else                   fsm_ev = hard_fault ? 3'd1 : (wcnt == 0) ? 3'd5 : 3'd0;
  end

  covergroup cg_slot @(posedge clk iff (rst_n && slot_stb));
    cp_miss   : coverpoint slot_miss;
    cp_state  : coverpoint st { bins warm = {ST_WARMUP}; bins run = {ST_RUN}; bins recov = {ST_RECOV}; illegal_bins bad = {3}; }
    cp_event  : coverpoint fsm_ev;
    cp_sat    : coverpoint f_sat;
    cp_lo     : coverpoint f_lo;
    cp_spike  : coverpoint f_spike;
    cp_flat   : coverpoint f_flat;
    cp_dup    : coverpoint slot_dup;
    cp_code   : coverpoint slot_data {
      bins min_code  = {-(1 << (DATA_W-1))};
      bins sat_lo    = {[-(1 << (DATA_W-1)) + 1 : SAT_LO_I]};
      bins mid       = {[SAT_LO_I + 1 : SAT_HI_I - 1]};
      bins sat_hi    = {[SAT_HI_I : (1 << (DATA_W-1)) - 2]};
      bins max_code  = {(1 << (DATA_W-1)) - 1};
    }
    x_state_event : cross cp_state, cp_event;
    x_miss_lo     : cross cp_miss, cp_lo;
    x_miss_dup    : cross cp_miss, cp_dup;
  endgroup

  covergroup cg_win @(posedge clk iff (rst_n && win_stb));
    cp_valid  : coverpoint {win_valid, win_interp} { bins invalid = {2'b00}; bins clean = {2'b10}; bins repaired = {2'b11}; illegal_bins impossible = {2'b01}; }
    cp_cause  : coverpoint win_cause;
    cp_nbad   : coverpoint win_nbad;
    cp_nmiss  : coverpoint nmiss_q;
    cp_pos1   : coverpoint mask_q iff (nmiss_q == 1) { bins pos[] = {[0:$]} with ($countones(item) == 1); }
    x_valid_nmiss : cross cp_valid, cp_nmiss;
  endgroup

  cg_slot u_cg_slot = new();
  cg_win  u_cg_win  = new();
`endif

endmodule
