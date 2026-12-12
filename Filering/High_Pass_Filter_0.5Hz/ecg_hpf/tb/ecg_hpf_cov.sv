`timescale 1ns/1ps
// ============================================================================
// ecg_hpf_cov.sv -- Cobertura FUNCIONAL del filtro paso alto (bins propios)
// ============================================================================
// Misma tecnica que ecg_val_cov.sv: el monitor OBSERVA al DUT (puertos + internas por bind)
// y cuenta escenarios de la especificacion en un array asociativo (Verilator 5.020 no
// soporta covergroup). Cada bin es un escenario que debe haberse visto al menos una vez.
// Cobertura de codigo != funcional: el codigo no pide "saturar en cada posicion de la ventana",
// "ventana valida justo tras REPRIME_WIN-1 invalidas" ni "overrun en cada estado de la FSM".
// ============================================================================
module ecg_hpf_cov #(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int OUT_W       = 12,
  parameter int FR          = 14,
  parameter int REPRIME_WIN = 4
)(
  input logic                       clk,
  input logic                       rst_n,
  input logic                       win_stb,
  input logic                       win_valid,
  input logic                       flt_stb,
  input logic                       flt_valid,
  input logic                       flt_primed,
  input logic                       flt_clip,
  input logic                       flt_overrun,
  input logic signed [DATA_W-1:0]   win_data [WIN_N],
  input logic [2:0]                 st,
  input logic [1:0]                 mode_q,
  input logic [$clog2(WIN_N)-1:0]   idx,
  input logic                       primed,
  input logic [$clog2(REPRIME_WIN+1)-1:0] gap_cnt,
  input logic                       valid_q,
  input logic                       prime_q,
  input logic                       corrupt,
  input logic                       clip_hi,
  input logic                       clip_lo,
  input logic signed [DATA_W+3+FR-1:0] y,
  input logic signed [DATA_W+3+FR-1:0] o_full
);

  localparam int ZW  = DATA_W + 3 + FR;
  localparam int S_IDLE = 0, S_P = 1, S_Y = 2, S_M1 = 3, S_M2 = 4, S_U = 5, S_DONE = 6;
  localparam int M_SKIP = 0, M_BRIDGE = 1, M_REAL = 2;
  localparam int OMAX = (1 << (OUT_W-1)) - 1, OMIN = -(1 << (OUT_W-1));

  int    cov [string];
  string names [$];
  bit    warned_unknown = 0;
  function automatic void decl(input string n); cov[n] = 0; names.push_back(n); endfunction
  function automatic void hit(input string n);
    if (!cov.exists(n)) begin
      if (!warned_unknown) $display("[COV] bin no declarado: %s", n);
      warned_unknown = 1;
    end else cov[n] = cov[n] + 1;
  endfunction

  initial begin
    // ---- como se acepta una ventana
    decl("acc.real_prime_first");   // valida, filtro nuevo (reset / overrun)
    decl("acc.real_prime_gap");     // valida tras >= REPRIME_WIN invalidas
    decl("acc.real_normal");
    decl("acc.bridge");             // invalida con puente
    decl("acc.skip_unprimed");      // invalida sin filtro inicializado
    decl("acc.skip_gap");           // invalida con >= REPRIME_WIN-1 previas
    for (int g = 0; g <= REPRIME_WIN; g++) begin
      decl($sformatf("gap.valid_at_%0d", g));     // contador de invalidas al llegar una valida
      decl($sformatf("gap.invalid_at_%0d", g));   // idem al llegar una invalida
    end
    decl("gap.valid_just_below_reprime");         // g = REPRIME_WIN-1: NO re-inicializa
    decl("gap.valid_at_reprime");                 // g = REPRIME_WIN  : re-inicializa
    decl("gap.saturated");                        // sigue invalida con el contador saturado
    // ---- tiempo
    decl("t.accept_at_stb_cycle");   // ventana aceptada en el mismo ciclo que flt_stb (espaciado minimo)
    decl("t.accept_idle");
    // ---- overrun
    decl("ovr.in_P");  decl("ovr.in_Y");  decl("ovr.in_M1");  decl("ovr.in_M2");
    decl("ovr.in_U");  decl("ovr.in_DONE");
    decl("ovr.corrupt_window");           // ventana que sale invalida por overrun
    decl("ovr.valid_after_corrupt");      // 1.a valida tras un overrun: se re-inicializa
    decl("ovr.on_invalid_window");        // overrun mientras se procesa una ventana invalida
    // ---- salida / saturacion
    decl("out.valid_primed");  decl("out.valid_normal");  decl("out.invalid");
    decl("out.valid_clip");    decl("out.valid_noclip");
    decl("clip.hi");  decl("clip.lo");  decl("clip.both_in_window");
    for (int i = 0; i < WIN_N; i++) begin
      decl($sformatf("clip.hi_at_idx_%0d", i));
      decl($sformatf("clip.lo_at_idx_%0d", i));
    end
    decl("edge.at_max");        // o_full == OMAX (no satura)
    decl("edge.above_max");     // OMAX+1 (satura)
    decl("edge.at_min");        // OMIN
    decl("edge.below_min");     // OMIN-1
    decl("edge.zero");
    decl("edge.y_gt_2x");       // |salida ideal| > 2*rango de entrada (cola del sobreimpulso, cota 2,4)
    // ---- aritmetica
    decl("rnd.tie_pos");        // y con parte fraccionaria exactamente 0,5 (y >= 0)
    decl("rnd.tie_neg");        // idem con y < 0
    decl("rnd.frac_zero");      // parte fraccionaria 0
    decl("y.neg"); decl("y.pos");
    decl("x.min"); decl("x.max"); decl("x.zero");     // extremos de entrada multiplicados por B0
    decl("prime.x0_neg"); decl("prime.x0_pos"); decl("prime.x0_zero");
    decl("prime.x0_min"); decl("prime.x0_max");
    // ---- FSM
    for (int s = 0; s <= S_DONE; s++) decl($sformatf("fsm.state_%0d", s));
    decl("fsm.p_to_y"); decl("fsm.y_to_m1"); decl("fsm.m1_to_m2"); decl("fsm.m2_to_u");
    decl("fsm.u_loop");  decl("fsm.u_done");  decl("fsm.done_idle");  decl("fsm.idle_hold");
    for (int i = 0; i < WIN_N; i++) decl($sformatf("idx.u_%0d", i));
    // ---- reset
    decl("rst.in_idle");  decl("rst.in_P");  decl("rst.in_Y");  decl("rst.in_M1");
    decl("rst.in_M2");    decl("rst.in_U");  decl("rst.in_DONE");
    decl("rst.while_primed");  decl("rst.first_after_reset_primes");
    decl("rst.flt_stb_cycle");
  end

  // ------------------------------------------------------------ monitor
  logic        past_valid = 0;
  logic        fresh = 1;            // ninguna ventana aceptada desde el ultimo reset
  logic        after_corrupt = 0;    // hubo una ventana corrupta y aun no ha entrado una valida
  logic        had_clip_hi = 0, had_clip_lo = 0;
  logic signed [ZW-1:0] fr_mask;
  assign fr_mask = (ZW'(1) <<< FR) - 1;

  // El reset es asincrono: en que estado de la FSM cayo se mira en el propio flanco de bajada.
  always @(negedge rst_n) begin
    if (past_valid) begin
      case (st)
        3'(S_IDLE): hit("rst.in_idle"); 3'(S_P): hit("rst.in_P");   3'(S_Y): hit("rst.in_Y");
        3'(S_M1):   hit("rst.in_M1");   3'(S_M2): hit("rst.in_M2"); 3'(S_U): hit("rst.in_U");
        3'(S_DONE): hit("rst.in_DONE");
        default: ;
      endcase
      if (primed)  hit("rst.while_primed");
      if (flt_stb) hit("rst.flt_stb_cycle");
    end
  end

  always @(posedge clk) if (!rst_n) begin
    fresh <= 1; after_corrupt <= 0;
  end else begin
    past_valid <= 1;

    // --- aceptacion de una ventana
    if (st == 3'(S_IDLE) && win_stb) begin
      hit("t.accept_idle");
      if (flt_stb) hit("t.accept_at_stb_cycle");
      fresh <= 0;
      if (win_valid) begin
        hit($sformatf("gap.valid_at_%0d", gap_cnt));
        if (gap_cnt == REPRIME_WIN - 1) hit("gap.valid_just_below_reprime");
        if (gap_cnt == REPRIME_WIN)     hit("gap.valid_at_reprime");
        if (!primed) begin
          hit("acc.real_prime_first");
          if (fresh)         hit("rst.first_after_reset_primes");
          if (after_corrupt) hit("ovr.valid_after_corrupt");
        end else if (gap_cnt >= REPRIME_WIN) hit("acc.real_prime_gap");
        else                                 hit("acc.real_normal");
        if (!primed || gap_cnt >= REPRIME_WIN) begin
          if (win_data[0] <  0) hit("prime.x0_neg");
          if (win_data[0] >  0) hit("prime.x0_pos");
          if (win_data[0] == 0) hit("prime.x0_zero");
          if (win_data[0] == -(1 << (DATA_W-1)))     hit("prime.x0_min");
          if (win_data[0] ==  (1 << (DATA_W-1)) - 1) hit("prime.x0_max");
        end
        after_corrupt <= 0;
      end else begin
        hit($sformatf("gap.invalid_at_%0d", gap_cnt));
        if (gap_cnt == REPRIME_WIN) hit("gap.saturated");
        if (!primed)                                 hit("acc.skip_unprimed");
        else if (gap_cnt >= REPRIME_WIN - 1)         hit("acc.skip_gap");
        else                                         hit("acc.bridge");
      end
      had_clip_hi <= 0; had_clip_lo <= 0;
    end

    // --- overrun (se observa el win_stb con el bloque ocupado)
    if (win_stb && st != 3'(S_IDLE)) begin
      case (st)
        3'(S_P):  hit("ovr.in_P");  3'(S_Y):  hit("ovr.in_Y");  3'(S_M1): hit("ovr.in_M1");
        3'(S_M2): hit("ovr.in_M2"); 3'(S_U):  hit("ovr.in_U");  3'(S_DONE): hit("ovr.in_DONE");
        default: ;
      endcase
      if (!valid_q) hit("ovr.on_invalid_window");
    end

    // --- FSM
    hit($sformatf("fsm.state_%0d", st));
    if (st == 3'(S_IDLE) && !win_stb) hit("fsm.idle_hold");
    if (st == 3'(S_P))  hit("fsm.p_to_y");
    if (st == 3'(S_Y))  hit("fsm.y_to_m1");
    if (st == 3'(S_M1)) hit("fsm.m1_to_m2");
    if (st == 3'(S_M2)) hit("fsm.m2_to_u");
    if (st == 3'(S_DONE)) hit("fsm.done_idle");

    // --- paso U: salida de la muestra
    if (st == 3'(S_U)) begin
      hit($sformatf("idx.u_%0d", idx));
      if (idx == WIN_N - 1) hit("fsm.u_done"); else hit("fsm.u_loop");
      if (mode_q == 2'(M_REAL)) begin
        if (clip_hi) begin hit("clip.hi"); hit($sformatf("clip.hi_at_idx_%0d", idx)); had_clip_hi <= 1; end
        if (clip_lo) begin hit("clip.lo"); hit($sformatf("clip.lo_at_idx_%0d", idx)); had_clip_lo <= 1; end
        if ((clip_hi && had_clip_lo) || (clip_lo && had_clip_hi)) hit("clip.both_in_window");
        if (o_full == ZW'(OMAX))     hit("edge.at_max");
        if (o_full == ZW'(OMAX + 1)) hit("edge.above_max");
        if (o_full == ZW'(OMIN))     hit("edge.at_min");
        if (o_full == ZW'(OMIN - 1)) hit("edge.below_min");
        if (o_full == 0)             hit("edge.zero");
        if (o_full >  ZW'(2 * OMAX) || o_full < ZW'(2 * OMIN)) hit("edge.y_gt_2x");
        if ((y & fr_mask) == (ZW'(1) <<< (FR-1))) begin
          if (y >= 0) hit("rnd.tie_pos"); else hit("rnd.tie_neg");
        end
        if ((y & fr_mask) == 0) hit("rnd.frac_zero");
        if (y < 0) hit("y.neg"); else if (y > 0) hit("y.pos");
      end
    end
    if (st == 3'(S_P) && mode_q == 2'(M_REAL)) begin
      if (win_data[idx] == -(1 << (DATA_W-1)))     hit("x.min");
      if (win_data[idx] ==  (1 << (DATA_W-1)) - 1) hit("x.max");
      if (win_data[idx] == 0)                      hit("x.zero");
    end

    // --- resultado de la ventana
    if (st == 3'(S_DONE)) begin
      if (corrupt) begin hit("ovr.corrupt_window"); after_corrupt <= 1; end
    end
    if (flt_stb) begin
      if (!flt_valid)       hit("out.invalid");
      else if (flt_primed)  hit("out.valid_primed");
      else                  hit("out.valid_normal");
      if (flt_valid && flt_clip)  hit("out.valid_clip");
      if (flt_valid && !flt_clip) hit("out.valid_noclip");
    end
  end

  // ------------------------------------------------------------ informe final
  final begin
    int hits, total;
    hits = 0; total = names.size();
    foreach (names[i]) if (cov[names[i]] > 0) hits++;
    $display("");
    $display("=============== COBERTURA FUNCIONAL (ecg_hpf) ===============");
    begin
      string cats [$];
      int    ct [string];
      int    ch [string];
      string cat;
      foreach (names[i]) begin
        cat = names[i];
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
    foreach (names[i]) $display("COVBIN %0d %s", cov[names[i]], names[i]);
  end
endmodule
