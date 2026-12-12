`timescale 1ns/1ps
// ============================================================================
// ecg_validator_tb.sv -- Testbench autoverificable del validador de muestras
// ============================================================================
// ARQUITECTURA (cada caja es un concepto de verificacion que conviene dominar):
//
//   +------------------------------------------------------------------+
//   | TESTS: dirigidos de esquina, exhaustivo (todas las mascaras de   |
//   |        huecos), aleatorio por "episodios", reset, timing         |
//   +----------------------------+-------------------------------------+
//                                | API de estimulo: send / miss / early /
//                                | send_at / miss_late / do_reset
//   +--------------------+   exp_slot()   +---------------------------+
//   | DRIVER             |--------------->| MODELO DE REFERENCIA      |
//   | (pulsos del ADC en |  "he enviado   | (nivel slot, sin reloj,   |
//   |  tiempos exactos)  |   esto"        |  escrito desde la spec)   |
//   +---------+----------+                +-------------+-------------+
//             | adc_valid/data/leadoff                  | exp_q (ventanas esperadas)
//             v                                         v
//   +--------------------+   win_*        +---------------------------+
//   |        DUT         |--------------->| SCOREBOARD (compara cada  |
//   +----+---------+-----+                |  ventana que sale del DUT)|
//        ^ bind     ^ bind                 +---------------------------+
//   ecg_val_checker  ecg_val_cov
//   (aserciones SVA) (cobertura funcional)
//
// IDEAS CLAVE
//  1. El modelo NO copia el RTL: el RTL genera "slots" con un temporizador y el
//     modelo recibe la INTENCION del test ("envio una muestra", "se pierde un
//     slot", "llega un duplicado") y calcula las ventanas esperadas con la
//     especificacion. Asi el temporizador del RTL queda verificado de verdad.
//  2. Tres oraculos independientes: scoreboard (modelo), aserciones (invariantes
//     cada ciclo) y chequeos con valores escritos a mano (expect_win/expect_data).
//  3. Las salidas de una ventana invalida (win_data) son "don't care": el
//     scoreboard solo compara win_data cuando win_valid=1 (contrato).
//  4. Coverage != calidad: por eso hay un script de mutantes (sim/mutants.py).
//
// PLUSARGS:  +TEST=<texto>  ejecuta solo los tests cuyo nombre lo contenga
//            +NRAND=<n>     slots del test aleatorio   +verilator+seed+<n>
// ============================================================================
module ecg_validator_tb;
  import ecg_val_pkg::*;

  // ---------------------------------------------------------------- parametros
  // Configuracion "rapida" por defecto: periodo de 24 ciclos en vez de 40000,
  // para simular millones de slots en segundos. Se sobreescriben con -G...
  parameter int DATA_W      = 12;
  parameter int WIN_N       = 12;
  parameter int PERIOD_CLKS = 24;
  parameter int SAT_MARGIN  = 8;
  parameter int SPIKE_TH    = 1024;
  parameter int FLAT_N      = 6;
  parameter int WARMUP_N    = 30;
  parameter int RECOV_N     = 10;
  parameter int MAX_INTERP  = 2;
  parameter int MISS_FAULT  = 4;
  parameter int SMOKE       = 0;      // 1: solo un subconjunto (config con parametros reales)

  localparam int TIMEOUT  = PERIOD_CLKS + PERIOD_CLKS/2;
  localparam int MIN_GAP  = PERIOD_CLKS/2;
  localparam int MID      = 1 << (DATA_W-1);
  localparam int MAXCODE  = (1 << DATA_W) - 1;
  localparam int SAT_HI_I = MID - 1 - SAT_MARGIN;     // valor con signo
  localparam int SAT_LO_I = -MID + SAT_MARGIN;
  localparam int S_WARM = 0, S_RUN = 1, S_RECOV = 2;

  // ---------------------------------------------------------------- DUT + reloj
  logic clk = 1'b0;
  always #5 clk = ~clk;                       // 100 MHz

  logic                      rst_n = 1'b0;
  logic                      adc_valid = 1'b0;
  logic [DATA_W-1:0]         adc_data = '0;
  logic                      adc_leadoff = 1'b0;
  logic                      win_stb;
  logic signed [DATA_W-1:0]  win_data [WIN_N];
  logic                      win_valid, win_interp;
  logic [$clog2(WIN_N+1)-1:0] win_nbad;
  logic [CAUSE_W-1:0]        win_cause;

  ecg_sample_validator #(
    .DATA_W(DATA_W), .WIN_N(WIN_N), .PERIOD_CLKS(PERIOD_CLKS), .SAT_MARGIN(SAT_MARGIN),
    .SPIKE_TH(SPIKE_TH), .FLAT_N(FLAT_N), .WARMUP_N(WARMUP_N), .RECOV_N(RECOV_N),
    .MAX_INTERP(MAX_INTERP), .MISS_FAULT(MISS_FAULT)
  ) dut (.*);

  // Checker (SVA) y monitor de cobertura: se acoplan al DUT sin tocar el RTL.
  bind ecg_sample_validator ecg_val_checker #(
    .DATA_W(DATA_W), .WIN_N(WIN_N), .PERIOD_CLKS(PERIOD_CLKS), .FLAT_N(FLAT_N),
    .WARMUP_N(WARMUP_N), .RECOV_N(RECOV_N), .MAX_INTERP(MAX_INTERP), .MISS_FAULT(MISS_FAULT)
  ) u_chk (.*, .st(st));   // st es un enum del DUT: conexion explicita (portable)

  bind ecg_sample_validator ecg_val_cov #(
    .DATA_W(DATA_W), .WIN_N(WIN_N), .PERIOD_CLKS(PERIOD_CLKS), .SAT_MARGIN(SAT_MARGIN),
    .SPIKE_TH(SPIKE_TH), .FLAT_N(FLAT_N), .WARMUP_N(WARMUP_N), .RECOV_N(RECOV_N),
    .MAX_INTERP(MAX_INTERP), .MISS_FAULT(MISS_FAULT)
  ) u_cov (.*, .st(st));

`ifdef WAVES
  initial begin $dumpfile("waves.vcd"); $dumpvars(0, ecg_validator_tb); end
`endif

  // ---------------------------------------------------------------- utilidades
  string cur_test = "init";
  int unsigned errors = 0, checks = 0;

  function automatic void err(input string s);
    errors++;
    if (errors <= 40) $display("[TB][ERR][%s] t=%0t %s", cur_test, $time, s);
  endfunction

  task automatic tb_fatal(input string s);
    $display("[TB][FATAL][%s] %s", cur_test, s);
    $display("RESULT: FAIL (error del testbench)");
    $finish;
  endtask

  // ============================================================================
  //  MODELO DE REFERENCIA (nivel slot)
  // ============================================================================
  // Entrada: slots (codigo ADC, missing?, leadoff, duplicado pendiente).
  // Salida : cola de ventanas esperadas. Escrito a partir de la especificacion
  // del contrato (cabecera del RTL), con una estructura distinta a la del RTL.
  typedef struct {
    logic [WIN_N*DATA_W-1:0] data;
    bit  valid;
    bit  interp;
    int  nbad;
    int  cause;
    int  id;
  } ewin_t;
  ewin_t exp_q [$];

  int  m_st, m_wcnt, m_prev, m_streak, m_missrun, m_idx, m_cause, m_bad;
  bit  m_prev_ok, m_dup_pend;
  int  m_w [WIN_N];
  bit  m_wm [WIN_N];
  int  m_wins, m_slots;
  int  tot_slots = 0;      // slots modelados en toda la simulacion (no se reinicia)

  function automatic void model_reset();
    m_st = S_WARM;  m_wcnt = WARMUP_N;
    m_prev = 0;     m_prev_ok = 0;
    m_streak = 0;   m_missrun = 0;
    m_idx = 0;      m_cause = 0;  m_bad = 0;
    m_dup_pend = 0;
    m_wins = 0;     m_slots = 0;
    for (int i = 0; i < WIN_N; i++) begin m_w[i] = 0; m_wm[i] = 0; end
    exp_q.delete();
  endfunction

  function automatic void exp_slot(input int code, input bit miss, input bit lo);
    int  d, ad, c, n_miss, v;
    bit  sat, spike, flat, stall, warm, hard, dup, adj, ok;
    ewin_t w;

    d   = code - MID;                              // offset binary -> con signo (aritmetica)
    dup = m_dup_pend;  m_dup_pend = 0;

    // ---- flags del slot (usan el estado ANTERIOR al slot)
    sat   = !miss && (d >= SAT_HI_I || d <= SAT_LO_I);
    ad    = (d > m_prev) ? (d - m_prev) : (m_prev - d);
    spike = !miss && m_prev_ok && (ad > SPIKE_TH);
    if (miss)                          m_streak = 0;
    else if (m_prev_ok && d == m_prev) m_streak = m_streak + 1;
    else                               m_streak = 1;
    flat  = !miss && (m_streak >= FLAT_N);
    m_missrun = miss ? m_missrun + 1 : 0;
    stall = (m_missrun >= MISS_FAULT);
    warm  = (m_st != S_RUN);
    hard  = sat || lo || stall;

    c = 0;
    if (sat)   c |= 1 << C_SAT;
    if (lo)    c |= 1 << C_LEADOFF;
    if (flat)  c |= 1 << C_FLAT;
    if (spike) c |= 1 << C_SPIKE;
    if (warm)  c |= 1 << C_WARMUP;
    if (dup)   c |= 1 << C_DUP;

    // ---- FSM de estabilizacion
    case (m_st)
      S_WARM:  if (lo)               m_wcnt = WARMUP_N;
               else if (m_wcnt == 0) m_st = S_RUN;
               else                  m_wcnt = m_wcnt - 1;
      S_RUN:   if (hard) begin m_st = S_RECOV; m_wcnt = RECOV_N; end
      S_RECOV: if (hard)             m_wcnt = RECOV_N;
               else if (m_wcnt == 0) m_st = S_RUN;
               else                  m_wcnt = m_wcnt - 1;
      default: ;
    endcase

    // ---- historia
    if (!miss) m_prev = d;
    m_prev_ok = !miss;

    // ---- acumulacion de ventana
    m_w[m_idx]  = miss ? 0 : d;
    m_wm[m_idx] = miss;
    m_cause |= c;
    if (miss || c != 0) m_bad = m_bad + 1;
    m_idx = m_idx + 1;
    m_slots = m_slots + 1;
    tot_slots = tot_slots + 1;

    if (m_idx == WIN_N) begin
      n_miss = 0;  adj = 0;
      for (int i = 0; i < WIN_N; i++)     if (m_wm[i]) n_miss++;
      for (int i = 0; i < WIN_N-1; i++)   if (m_wm[i] && m_wm[i+1]) adj = 1;
      ok = (n_miss <= MAX_INTERP) && !m_wm[0] && !m_wm[WIN_N-1] && !adj;

      w.valid  = (m_cause == 0) && (n_miss == 0 || ok);
      w.interp = (m_cause == 0) && (n_miss != 0) && ok;
      w.cause  = m_cause | ((n_miss != 0 && !ok) ? (1 << C_GAP) : 0);
      w.nbad   = m_bad;
      w.id     = m_wins;
      w.data   = '0;
      for (int i = 0; i < WIN_N; i++) begin
        v = m_w[i];
        // promedio de vecinos con redondeo hacia -infinito (>>> aritmetico)
        if (m_wm[i] && i > 0 && i < WIN_N-1) v = (m_w[i-1] + m_w[i+1]) >>> 1;
        w.data[i*DATA_W +: DATA_W] = DATA_W'(v);
      end
      exp_q.push_back(w);

      m_wins = m_wins + 1;
      m_idx = 0;  m_cause = 0;  m_bad = 0;
      for (int i = 0; i < WIN_N; i++) m_wm[i] = 0;
    end
  endfunction

  // ============================================================================
  //  SCOREBOARD
  // ============================================================================
  int win_idx_rst   = 0;     // ventanas publicadas desde el ultimo reset
  int first_valid   = -1;    // indice de la 1.a ventana valida desde el reset
  int win_total     = 0;
  logic [DATA_W-1:0] got_u, exp_u;

  always @(posedge clk) begin
    if (!rst_n) begin
      win_idx_rst = 0;
      first_valid = -1;
    end else if (win_stb) begin
      ewin_t e;
      win_total++;
      if (win_valid && first_valid < 0) first_valid = win_idx_rst;
      win_idx_rst++;
      if (exp_q.size() == 0) begin
        err($sformatf("ventana INESPERADA (el modelo no esperaba ninguna) valid=%0b cause=%07b", win_valid, win_cause));
      end else begin
        e = exp_q.pop_front();
        checks++;
        if (win_valid  !== e.valid)  err($sformatf("ventana #%0d win_valid=%0b esperado=%0b (cause dut=%07b exp=%07b)", e.id, win_valid, e.valid, win_cause, e.cause[CAUSE_W-1:0]));
        if (win_interp !== e.interp) err($sformatf("ventana #%0d win_interp=%0b esperado=%0b", e.id, win_interp, e.interp));
        if (int'(win_nbad) !== e.nbad)    err($sformatf("ventana #%0d win_nbad=%0d esperado=%0d", e.id, win_nbad, e.nbad));
        if (int'(win_cause) !== e.cause)  err($sformatf("ventana #%0d win_cause=%07b esperado=%07b", e.id, win_cause, e.cause[CAUSE_W-1:0]));
        if (e.valid) begin
          for (int i = 0; i < WIN_N; i++) begin
            got_u = win_data[i];
            exp_u = e.data[i*DATA_W +: DATA_W];
            if (got_u !== exp_u) err($sformatf("ventana #%0d win_data[%0d]=%0d esperado=%0d", e.id, i, $signed(got_u), $signed(exp_u)));
          end
        end
      end
    end
  end

  // ============================================================================
  //  DRIVER
  // ============================================================================
  // `since` = flancos transcurridos desde el ultimo flanco de muestra ACEPTADA
  // (el mismo reloj que usa el temporizador del DUT). Con el se colocan los
  // pulsos con precision de ciclo: p.ej. el ultimo instante aceptable es
  // since = TIMEOUT+1 y el primero que ya es "muestra tardia" es TIMEOUT+2.
  int  since     = 0;
  int  pend_miss = 0;      // slots missing declarados desde la ultima muestra aceptada
  bit  lo_level  = 0;      // nivel de adc_leadoff
  int  last_code = MID;
  int  ecg_n     = 0;
  int  cyc       = 0;

  // un ciclo de reloj: las entradas cambian en el flanco de BAJADA (lejos del
  // flanco activo -> sin carreras) y el DUT las muestrea en el siguiente flanco
  // de SUBIDA. Con adc_valid=0 el bus de datos lleva BASURA aleatoria a proposito:
  // asi se detecta un RTL que muestree adc_data sin mirar adc_valid.
  task automatic cycle(input bit v, input logic [DATA_W-1:0] d);
    @(negedge clk);
    adc_valid   = v;
    adc_data    = d;
    adc_leadoff = lo_level;
    since++;
    cyc++;
  endtask

  task automatic idle1();
    cycle(1'b0, DATA_W'($urandom));
  endtask

  task automatic wait_since(input int target);
    while (since < target) idle1();
  endtask

  task automatic drain(input int n = 6);
    repeat (n) idle1();
  endtask

  // Reset ASINCRONO en un instante aleatorio entre flancos.
  // pre_edges: flancos de reloj que se dejan pasar antes de pulsar el reset (permite
  // pulsarlo con un slot o una ventana "en vuelo" por el pipeline del DUT).
  task automatic do_reset(input int hold = 3, input bit with_valid = 0, input int pre_edges = 0);
    int dly;
    dly = $urandom_range(8, 1);
    @(posedge clk);
    repeat (pre_edges) @(posedge clk);
    repeat (dly) #1;                  // (un retardo con $urandom_range directo no compila en Verilator 5.020)
    rst_n = 1'b0;
    if (with_valid) begin adc_valid = 1'b1; adc_data = DATA_W'($urandom); end
    else            begin adc_valid = 1'b0; end
    repeat (hold) @(posedge clk);
    @(negedge clk);
    adc_valid = 1'b0;
    rst_n     = 1'b1;                 // el 1.er flanco tras soltar ya ve rst_n=1
    model_reset();
    since     = MIN_GAP + 1;          // tmr arranca en MIN_GAP: ver contrato
    pend_miss = 0;
    lo_level  = 0;
    last_code = MID;
  endtask

  // pulso aceptado en since==k (relativo a la ultima muestra aceptada)
  task automatic send_at(input int k, input int code, input bit lo = 0);
    if (since >= k) tb_fatal($sformatf("send_at(%0d): tarde (since=%0d)", k, since));
    lo_level = lo;
    wait_since(k - 1);
    cycle(1'b1, DATA_W'(code));
    since = 0;
    exp_slot(code, 1'b0, lo);
    pend_miss = 0;
    last_code = code;
  endtask

  // muestra "normal": llega (1+huecos pendientes) periodos despues, +- jitter
  // Si un drain() previo ya consumio el margen, la muestra sale "lo antes posible"
  // (sigue siendo una muestra tardia valida mientras no cruce el siguiente timeout).
  task automatic send(input int code, input bit lo = 0, input int jit = 0);
    int k;
    k = (pend_miss + 1) * PERIOD_CLKS + jit;
    if (k <= since) k = since + 1;
    if (k > TIMEOUT + 1 + pend_miss * PERIOD_CLKS) tb_fatal($sformatf("send(): cruzaria el siguiente timeout (k=%0d)", k));
    send_at(k, code, lo);
  endtask

  // La muestra NO llega: el DUT declara slot missing en since = TIMEOUT+1+j*P
  task automatic miss(input bit lo = 0);
    int decl;
    decl = TIMEOUT + 1 + pend_miss * PERIOD_CLKS;
    if (since >= decl - 3) tb_fatal("miss(): tarde");
    wait_since(decl - 3);
    lo_level = lo;                       // nivel que vera el timeout
    exp_slot(0, 1'b1, lo);
    pend_miss++;
    wait_since(decl + 2);
  endtask

  // slot missing y MUESTRA TARDIA aceptada `delay` ciclos despues de la
  // declaracion (delay=1: el ciclo siguiente -> dos slot_stb seguidos).
  task automatic miss_late(input bit lo_m, input int delay, input int code, input bit lo = 0);
    int decl;
    decl = TIMEOUT + 1 + pend_miss * PERIOD_CLKS;
    if (since >= decl - 3) tb_fatal("miss_late(): tarde");
    wait_since(decl - 3);
    lo_level = lo_m;
    exp_slot(0, 1'b1, lo_m);
    pend_miss++;
    wait_since(decl + delay - 1);
    lo_level = lo;
    cycle(1'b1, DATA_W'(code));
    since = 0;
    exp_slot(code, 1'b0, lo);
    pend_miss = 0;
    last_code = code;
  endtask

  // pulso ADC "demasiado pronto" (duplicado): since==k <= MIN_GAP, se descarta
  // y marca el SIGUIENTE slot con C_DUP.
  task automatic early(input int k);
    if (pend_miss != 0) tb_fatal("early(): solo valido sin huecos pendientes");
    if (k > MIN_GAP)    tb_fatal("early(): k > MIN_GAP no seria duplicado");
    if (since >= k)     tb_fatal("early(): tarde");
    wait_since(k - 1);
    cycle(1'b1, DATA_W'($urandom));
    m_dup_pend = 1;
  endtask

  // forma de onda "tipo ECG" (R de ~300 codigos, ruido +-3). Pasos pequenos
  // (<<SPIKE_TH), lejos de la saturacion y NUNCA dos muestras iguales seguidas.
  function automatic int next_clean();
    int ph, v;
    ph = ecg_n % 100;
    ecg_n++;
    v = MID;
    if      (ph >= 20 && ph < 24) v += (ph - 19) * 75;
    else if (ph >= 24 && ph < 28) v += (28 - ph) * 75;
    else if (ph >= 50 && ph < 70) v += 60 - ((ph - 60) * (ph - 60)) / 2;
    v += $urandom_range(6, 0) - 3;
    if (v == last_code) v = v + 1;
    return v;
  endfunction

  // ---- ventanas "a mano": pw=codigos, ph=huecos, pl=leadoff por posicion
  int               pw [WIN_N];
  bit [WIN_N-1:0]   ph_mask, pl_mask;

  task automatic play();
    for (int i = 0; i < WIN_N; i++) begin
      if (ph_mask[i]) miss(pl_mask[i]);
      else            send(pw[i], pl_mask[i]);
    end
  endtask

  task automatic win_ramp(input int start, input int step);
    for (int i = 0; i < WIN_N; i++) pw[i] = start + step * i;
    ph_mask = '0;  pl_mask = '0;
  endtask

  // llevar la senal a `target` con pasos <= 300 (sin provocar spikes ni saturacion)
  task automatic ramp_to(input int target);
    int c;
    while (last_code != target) begin
      if      (target - last_code > 300) c = last_code + 300;
      else if (last_code - target > 300) c = last_code - 300;
      else                               c = target;
      send(c);
    end
  endtask

  // ---- utilidades de test
  task automatic begin_test(input string name);
    cur_test = name;
    $display("[TB] --- %s ---", name);
    do_reset();
  endtask

  task automatic end_test();
    drain(6);
    if (exp_q.size() != 0) err($sformatf("%0d ventana(s) esperadas no llegaron", exp_q.size()));
  endtask

  // llevar al DUT a RUN y alineado al principio de ventana con datos limpios
  task automatic to_run(input bit aligned = 1);
    int guard = 0;
    while (!(m_st == S_RUN && (!aligned || m_idx == 0))) begin
      send(next_clean());
      guard++;
      if (guard > 4 * (WARMUP_N + RECOV_N) + 8 * WIN_N) tb_fatal("to_run no converge");
    end
  endtask

  task automatic send_clean(input int n);
    repeat (n) send(next_clean());
  endtask

  // Chequeo contra valores escritos a mano (oraculo independiente del modelo).
  // Mira la ULTIMA ventana publicada (las salidas se mantienen).
  task automatic expect_win(input bit v, input bit i, input int nb, input int cause, input string what);
    drain(6);
    checks++;
    if (win_valid !== v || win_interp !== i || int'(win_nbad) !== nb || int'(win_cause) !== cause)
      err($sformatf("%s: DUT valid=%0b interp=%0b nbad=%0d cause=%07b | esperado valid=%0b interp=%0b nbad=%0d cause=%07b",
                    what, win_valid, win_interp, win_nbad, win_cause, v, i, nb, cause[CAUSE_W-1:0]));
  endtask

  task automatic expect_data(input int pos, input int exp_signed, input string what);
    checks++;
    if (int'(win_data[pos]) !== exp_signed)
      err($sformatf("%s: win_data[%0d]=%0d esperado=%0d", what, pos, win_data[pos], exp_signed));
  endtask

  function automatic bit find_sub(input string hay, input string needle);
    for (int i = 0; i + needle.len() <= hay.len(); i++)
      if (hay.substr(i, i + needle.len() - 1) == needle) return 1;
    return 0;
  endfunction

  // +TEST=<texto>: solo corren los tests cuyo nombre contiene <texto>
  function automatic bit selected(input string name);
    string s;
    if ($value$plusargs("TEST=%s", s)) return find_sub(name, s);
    return 1;
  endfunction

  // ============================================================================
  //  TESTS
  // ============================================================================

  // T00 -- SMOKE con los parametros REALES (periodo 40000, calentamiento 750...) ------
  // Un solo calentamiento (750 slots x 40000 ciclos = 30M ciclos). Sirve para
  // comprobar que los anchos de contador y los parametros por defecto funcionan
  // (los contadores de 16 bits solo se ejercitan al 100% con el periodo real) y
  // para el toggle coverage de tmr/wcnt.
  task automatic t_smoke_real();
    int exp_first;
    begin_test("t00_smoke_parametros_reales");
    exp_first = (WARMUP_N + 1 + WIN_N - 1) / WIN_N;
    to_run();
    send_clean(2 * WIN_N);
    checks++;
    if (first_valid != exp_first) err($sformatf("smoke: 1.a ventana valida=%0d esperada=%0d", first_valid, exp_first));
    expect_win(1, 0, 0, 0, "smoke: ventana limpia");
    // hueco aislado -> reparada ; dos seguidos -> descartada
    win_ramp(2000, 10);  ph_mask = 12'h020;  play();  expect_win(1, 1, 1, 0, "smoke: hueco interior");
    win_ramp(2000, 10);  ph_mask = 12'h030;  play();  expect_win(0, 0, 2, 1 << C_GAP, "smoke: huecos consecutivos");
    to_run();
    // duplicado y muestra tardia justo tras un hueco (dos slot_stb seguidos)
    for (int i = 0; i < WIN_N; i++) begin
      if (i == 4) early(MIN_GAP);
      send(next_clean());
    end
    expect_win(0, 0, 1, 1 << C_DUP, "smoke: duplicado");
    send_clean(WIN_N - 1);
    miss_late(0, 1, next_clean(), 1'b1);
    send_clean(WIN_N - 1);
    expect_win(0, 0, WIN_N, (1 << C_LEADOFF) | (1 << C_WARMUP), "smoke: lead-off tras cierre con 2 slots seguidos");
    // la recuperacion real dura RECOV_N slots
    send_clean(RECOV_N + 2 * WIN_N);
    to_run();
    // saturacion -> RECOV real
    pw[0] = 2448; pw[1] = 2848; pw[2] = 3248; pw[3] = 3648; pw[4] = 4048;
    pw[5] = MID + SAT_HI_I; pw[6] = 3648; pw[7] = 3248; pw[8] = 2848; pw[9] = 2448; pw[10] = 2248; pw[11] = 2048;
    ph_mask = '0;  pl_mask = '0;
    play();  expect_win(0, 0, WIN_N - 5, (1 << C_SAT) | (1 << C_WARMUP), "smoke: saturacion");
    send_clean(RECOV_N + 2 * WIN_N);
    // flatline real (FLAT_N muestras iguales)
    to_run();
    for (int k = 0; k < FLAT_N + 2; k++) send(2100);
    send_clean(2 * WIN_N);
    end_test();
  endtask

  // T01 -- reset y ADC parado ---------------------------------------------------
  task automatic t_reset_and_dead_adc();
    begin_test("t01_reset_y_adc_parado");
    // tras el reset, todas las salidas a 0
    checks++;
    if (win_stb || win_valid || win_interp || win_nbad != 0 || win_cause != 0) err("salidas no nulas tras reset");
    for (int i = 0; i < WIN_N; i++) if (win_data[i] !== '0) err("win_data no nulo tras reset");
    // ADC parado: sin ningun pulso. El DUT debe seguir generando slots missing
    // cada PERIOD_CLKS (ventanas de 12 huecos, siempre invalidas).
    repeat (3 * WIN_N) miss();
    end_test();
    expect_win(0, 0, WIN_N, (1 << C_GAP) | (1 << C_WARMUP), "adc parado");
    // el ADC vuelve: se recupera
    to_run();
    send_clean(2 * WIN_N);
    expect_win(1, 0, 0, 0, "tras recuperar el ADC");
    end_test();
  endtask

  // T02 -- calentamiento ----------------------------------------------------------
  task automatic t_warmup();
    int exp_first;
    begin_test("t02_calentamiento");
    // WARMUP_N+1 slots marcados; la 1.a ventana valida es la primera completa
    // posterior: indice = ceil((WARMUP_N+1)/WIN_N)   (calculo a mano)
    exp_first = (WARMUP_N + 1 + WIN_N - 1) / WIN_N;
    send_clean(WIN_N);
    expect_win(0, 0, WIN_N, 1 << C_WARMUP, "1.a ventana (calentamiento)");
    send_clean((exp_first + 2) * WIN_N - WIN_N);
    drain(6);
    checks++;
    if (first_valid != exp_first)
      err($sformatf("1.a ventana valida=%0d esperada=%0d", first_valid, exp_first));
    expect_win(1, 0, 0, 0, "ventana limpia tras calentamiento");
    end_test();

    // un electrodo suelto DURANTE el calentamiento reinicia la cuenta
    begin_test("t02b_leadoff_en_calentamiento");
    send_clean(WARMUP_N / 2);
    send(next_clean(), 1'b1);              // lead-off: recarga WARMUP_N
    send_clean(2 * WARMUP_N + 2 * WIN_N);
    end_test();
  endtask

  // T02c -- la 1.a muestra tras el reset no tiene "muestra previa" ---------------------
  // Si empieza MUY lejos del punto medio (> SPIKE_TH) NO puede ser un spike: no hay
  // con que compararla. La v1 la comparaba contra un 0 inventado (prev_data reset=0)
  // y marcaba C_SPIKE de mas. (Lo destapo el test de mutaciones: ningun test previo
  // empezaba lejos del punto medio.)
  task automatic t_first_sample_after_reset();
    begin_test("t02c_primera_muestra_tras_reset_alta");
    send(MID + SPIKE_TH + 200);
    ramp_to(MID);                          // vuelta suave (pasos <= 300)
    while (m_idx != 0) send(next_clean()); // completar la 1.a ventana
    expect_win(0, 0, WIN_N, 1 << C_WARMUP, "1.a muestra alta tras reset: solo WARMUP");
    end_test();
    begin_test("t02c_primera_muestra_tras_reset_baja");
    send(MID - SPIKE_TH - 200);
    ramp_to(MID);
    while (m_idx != 0) send(next_clean());
    expect_win(0, 0, WIN_N, 1 << C_WARMUP, "1.a muestra baja tras reset: solo WARMUP");
    end_test();
  endtask

  // T03 -- datos limpios: paso del dato y conversion de offset -------------------
  task automatic t_clean_and_codes();
    int sent [WIN_N];
    int c;
    begin_test("t03_datos_limpios");
    to_run();
    for (int i = 0; i < WIN_N; i++) begin
      c = next_clean();
      sent[i] = c;
      send(c);
    end
    expect_win(1, 0, 0, 0, "ventana limpia");
    for (int i = 0; i < WIN_N; i++) expect_data(i, sent[i] - 2048, "conversion offset-binary");
    end_test();

    // barrido de TODOS los codigos no saturados (paso 1): toggle de los 12 bits
    // y de la conversion. Los saltos desde ~2048 hasta los extremos son "spikes"
    // (el modelo lo sabe); el barrido en si es continuo.
    begin
      begin_test("t03b_barrido_codigos");
      to_run();
      for (int code = MID + SAT_LO_I + 1; code <= MID + SAT_HI_I - 1; code++) send(code);
      for (int code = MID + SAT_HI_I - 2;  code >= MID + SAT_LO_I + 1; code--) send(code);
      end_test();
    end
  endtask

  // T04 -- interpolacion dirigida (valores hechos a mano) ------------------------
  task automatic t_interp_directed();
    begin_test("t04_interpolacion_dirigida");
    to_run();

    // A) hueco interior, suma impar POSITIVA: vecinos 2100 y 2103
    //    con signo 52 y 55 -> (52+55)>>>1 = 53  (53.5 redondea a -inf)
    win_ramp(2060, 10);  pw[4] = 2100;  pw[5] = 0;  pw[6] = 2103;  ph_mask = 12'h020;
    play();  expect_win(1, 1, 1, 0, "A hueco interior");
    expect_data(5, 53, "A interpolacion positiva impar");
    to_run();

    // B) suma impar NEGATIVA: vecinos 1950 y 1953 -> -98,-95 -> floor(-96.5) = -97
    //    (si fuera "truncar hacia cero" saldria -96: aqui se fija el redondeo)
    win_ramp(1900, 10);  pw[5] = 1950;  pw[6] = 0;  pw[7] = 1953;  ph_mask = 12'h040;
    play();  expect_win(1, 1, 1, 0, "B hueco interior negativo");
    expect_data(6, -97, "B interpolacion negativa impar (floor)");
    to_run();

    // C) dos huecos NO consecutivos (2 y 8) sobre una rampa lineal: se recupera exacto
    win_ramp(2000, 10);  ph_mask = 12'h104;
    play();  expect_win(1, 1, 2, 0, "C dos huecos aislados");
    expect_data(2, 2020 - 2048, "C rampa pos 2");
    expect_data(8, 2080 - 2048, "C rampa pos 8");
    to_run();

    // D) dos huecos CONSECUTIVOS -> ventana descartada
    win_ramp(2000, 10);  ph_mask = 12'h030;
    play();  expect_win(0, 0, 2, 1 << C_GAP, "D huecos consecutivos");
    to_run();

    // E) tres huecos aislados (> MAX_INTERP) -> descartada
    win_ramp(2000, 10);  ph_mask = 12'h112;
    play();  expect_win(0, 0, 3, 1 << C_GAP, "E tres huecos");
    to_run();

    // F) hueco en la 1.a y en la ultima posicion: no hay vecino -> descartada
    win_ramp(2000, 10);  ph_mask = 12'h001;
    play();  expect_win(0, 0, 1, 1 << C_GAP, "F hueco en pos 0");
    to_run();
    win_ramp(2000, 10);  ph_mask = 12'h800;
    play();  expect_win(0, 0, 1, 1 << C_GAP, "F hueco en pos 11");
    to_run();
    win_ramp(2000, 10);  ph_mask = 12'h801;
    play();  expect_win(0, 0, 2, 1 << C_GAP, "F huecos en ambos extremos");
    to_run();

    // G) ventana entera de huecos (ADC parado 12 slots) -> stall -> RECOV
    ph_mask = '1;  pl_mask = '0;
    // 12 huecos seguidos: GAP, y a partir del 4.o (MISS_FAULT) fallo duro -> las ultimas
    // muestras salen ademas con WARMUP
    play();  expect_win(0, 0, WIN_N, (1 << C_GAP) | (1 << C_WARMUP), "G todo huecos");
    end_test();
  endtask

  // T05 -- barrido EXHAUSTIVO de las 2^12 mascaras de huecos --------------------
  // Con 12 posiciones el espacio entero cabe en el presupuesto: no se muestrea,
  // se prueba TODO. Cada ventana se compara contra el modelo.
  task automatic t_exhaustive_masks();
    begin_test("t05_exhaustivo_mascaras");
    for (int mask = 0; mask < (1 << WIN_N); mask++) begin
      to_run();
      for (int i = 0; i < WIN_N; i++) begin
        if (mask[i]) miss();
        else         send(next_clean());
      end
    end
    end_test();
  endtask

  // T06 -- salto brusco (spike) en las fronteras -----------------------------------
  task automatic t_spike();
    begin_test("t06_spike");
    to_run();
    // |dx| = SPIKE_TH exacto: NO es spike
    ramp_to(MID);  to_run();
    win_ramp(1600, 3);  for (int i = 6; i < WIN_N; i++) pw[i] = pw[5] + SPIKE_TH + 3 * (i - 6);
    play();  expect_win(1, 0, 0, 0, "salto == SPIKE_TH (no spike)");
    // |dx| = SPIKE_TH+1: spike (solo esa muestra: nbad=1)
    ramp_to(MID);  to_run();
    win_ramp(1600, 3);  for (int i = 6; i < WIN_N; i++) pw[i] = pw[5] + SPIKE_TH + 1 + 3 * (i - 6);
    play();  expect_win(0, 0, 1, 1 << C_SPIKE, "salto == SPIKE_TH+1");
    // salto NEGATIVO de SPIKE_TH+1
    ramp_to(MID);  to_run();
    win_ramp(3000, 3);  for (int i = 6; i < WIN_N; i++) pw[i] = pw[5] - SPIKE_TH - 1 + 3 * (i - 6);
    play();  expect_win(0, 0, 1, 1 << C_SPIKE, "salto negativo SPIKE_TH+1");
    // salto NEGATIVO de exactamente SPIKE_TH: no es spike
    ramp_to(MID);  to_run();
    win_ramp(3000, 3);  for (int i = 6; i < WIN_N; i++) pw[i] = pw[5] - SPIKE_TH + 3 * (i - 6);
    play();  expect_win(1, 0, 0, 0, "salto negativo == SPIKE_TH");
    // ida y vuelta: dos saltos -> nbad=2
    ramp_to(MID);  to_run();
    win_ramp(1600, 3);  pw[6] = pw[5] + SPIKE_TH + 1;  for (int i = 7; i < WIN_N; i++) pw[i] = pw[5] - 2 + 3 * (i - 7);
    play();  expect_win(0, 0, 2, 1 << C_SPIKE, "spike ida y vuelta");
    // salto justo DESPUES de un hueco: no se evalua (!prev_miss) -> ventana valida
    ramp_to(MID);  to_run();
    win_ramp(1600, 3);  pw[6] = 0;  ph_mask = 12'h040;
    for (int i = 7; i < WIN_N; i++) pw[i] = pw[5] + SPIKE_TH + 600 + 3 * (i - 6);
    play();  expect_win(1, 1, 1, 0, "salto tras hueco: no se detecta (limitacion documentada)");
    // el salto en la 1.a muestra se mide contra la ULTIMA de la ventana anterior
    ramp_to(MID);  to_run();
    win_ramp(1600, 3);
    play();  expect_win(1, 0, 0, 0, "ventana previa");
    win_ramp(pw[WIN_N-1] + SPIKE_TH + 1, 3);
    play();  expect_win(0, 0, 1, 1 << C_SPIKE, "salto en pos 0 vs ventana anterior");
    end_test();
  endtask

  // T07 -- saturacion en la frontera exacta ---------------------------------------
  task automatic t_saturation();
    int hi_ok, hi_sat, lo_ok, lo_sat;
    hi_ok  = MID + SAT_HI_I - 1;     // 4086: NO satura
    hi_sat = MID + SAT_HI_I;         // 4087: satura
    lo_ok  = MID + SAT_LO_I + 1;     //    9: NO satura
    lo_sat = MID + SAT_LO_I;         //    8: satura
    begin_test("t07_saturacion");
    to_run();
    // subir en pasos de 400 hasta el codigo JUSTO por debajo del umbral y volver
    pw[0] = 2448; pw[1] = 2848; pw[2] = 3248; pw[3] = 3648; pw[4] = 4048;
    pw[5] = hi_ok; pw[6] = 4048; pw[7] = 3648; pw[8] = 3248; pw[9] = 2848; pw[10] = 2448; pw[11] = 2048;
    ph_mask = '0;  pl_mask = '0;
    play();  expect_win(1, 0, 0, 0, "codigo justo bajo el umbral alto: no satura");
    to_run();
    // el codigo exacto del umbral SI satura (idx 5): SAT + WARMUP (RECOV) en las 6 siguientes -> nbad=7
    pw[5] = hi_sat; pw[6] = 3648; pw[7] = 3248; pw[8] = 2848; pw[9] = 2448; pw[10] = 2248; pw[11] = 2048;
    play();  expect_win(0, 0, WIN_N - 5, (1 << C_SAT) | (1 << C_WARMUP), "umbral alto exacto");
    to_run();
    // lado bajo
    pw[0] = 1648; pw[1] = 1248; pw[2] = 848; pw[3] = 448; pw[4] = 100;
    pw[5] = lo_ok; pw[6] = 100; pw[7] = 448; pw[8] = 848; pw[9] = 1248; pw[10] = 1648; pw[11] = 2048;
    play();  expect_win(1, 0, 0, 0, "codigo justo sobre el umbral bajo: no satura");
    to_run();
    pw[5] = lo_sat; pw[6] = 100; pw[7] = 448; pw[8] = 848; pw[9] = 1248; pw[10] = 1648; pw[11] = 2048;
    play();  expect_win(0, 0, WIN_N - 5, (1 << C_SAT) | (1 << C_WARMUP), "umbral bajo exacto");
    to_run();
    // rails absolutos 4095 y 0
    pw[0] = 2448; pw[1] = 2848; pw[2] = 3248; pw[3] = 3648; pw[4] = 4048;
    pw[5] = MAXCODE; pw[6] = 4048; pw[7] = 3648; pw[8] = 3248; pw[9] = 2848; pw[10] = 2448; pw[11] = 2048;
    play();  expect_win(0, 0, WIN_N - 5, (1 << C_SAT) | (1 << C_WARMUP), "rail superior 4095");
    to_run();
    pw[0] = 1648; pw[1] = 1248; pw[2] = 848; pw[3] = 448; pw[4] = 100;
    pw[5] = 0; pw[6] = 100; pw[7] = 448; pw[8] = 848; pw[9] = 1248; pw[10] = 1648; pw[11] = 2048;
    play();  expect_win(0, 0, WIN_N - 5, (1 << C_SAT) | (1 << C_WARMUP), "rail inferior 0");
    // saturacion en la ULTIMA posicion: la ventana solo lleva SAT (sin WARMUP)
    ramp_to(MID);  to_run();
    pw[0] = 2448; pw[1] = 2848; pw[2] = 3248; pw[3] = 3648; pw[4] = 4048;
    for (int i = 5; i < WIN_N - 1; i++) pw[i] = 4048 + 2 * (i - 4);
    pw[WIN_N-1] = hi_sat;  ph_mask = '0;  pl_mask = '0;
    play();  expect_win(0, 0, 1, 1 << C_SAT, "saturacion en la ultima posicion");
    ramp_to(MID);
    // nueva saturacion DENTRO de la recuperacion: recarga RECOV_N
    to_run();
    pw[5] = hi_sat; pw[6] = hi_sat + 1; pw[7] = 3648; pw[8] = 3248; pw[9] = 2848; pw[10] = 2448; pw[11] = 2048;
    pw[0] = 2448; pw[1] = 2848; pw[2] = 3248; pw[3] = 3648; pw[4] = 4048;
    play();
    send_clean(3 * WIN_N + RECOV_N);
    end_test();
  endtask

  // T08 -- electrodo suelto ------------------------------------------------------------
  task automatic t_leadoff();
    begin_test("t08_leadoff");
    to_run();
    // lead-off en la ULTIMA muestra: solo LEADOFF (sin WARMUP en esa ventana)
    win_ramp(2000, 10);  pl_mask = 12'h800;
    play();  expect_win(0, 0, 1, 1 << C_LEADOFF, "leadoff en pos 11");
    to_run();
    // lead-off en la pos 3: LEADOFF + WARMUP en las 8 siguientes
    win_ramp(2000, 10);  pl_mask = 12'h008;
    play();  expect_win(0, 0, 1 + (WIN_N - 4), (1 << C_LEADOFF) | (1 << C_WARMUP), "leadoff en pos 3");
    // lead-off sostenido: RECOV se recarga mientras dure
    pl_mask = '0;
    for (int k = 0; k < RECOV_N + 6; k++) send(next_clean(), 1'b1);
    send_clean(2 * WIN_N + RECOV_N);
    to_run();
    // lead-off visto en un slot MISSING (se muestrea en el timeout)
    win_ramp(2000, 10);  ph_mask = 12'h040;  pl_mask = 12'h040;
    play();
    send_clean(2 * WIN_N + RECOV_N);
    to_run();
    // lead-off que parpadea
    for (int k = 0; k < 24; k++) send(next_clean(), k[1]);
    send_clean(2 * WIN_N + RECOV_N);
    end_test();
  endtask

  // T09 -- senal congelada (flatline) ----------------------------------------------------
  task automatic t_flat();
    begin_test("t09_flat");
    to_run();
    // FLAT_N-1 muestras iguales: NO es flat
    if (FLAT_N + 3 <= WIN_N - 2) begin
      win_ramp(2000, 10);
      for (int i = 2; i < 2 + FLAT_N - 1; i++) pw[i] = 2100;
      for (int i = 2 + FLAT_N - 1; i < WIN_N; i++) pw[i] = 2110 + 5 * i;
      play();  expect_win(1, 0, 0, 0, "FLAT_N-1 iguales");
      to_run();
      // FLAT_N iguales: flag en la FLAT_N-esima (nbad=1)
      win_ramp(2000, 10);
      for (int i = 2; i < 2 + FLAT_N; i++) pw[i] = 2100;
      for (int i = 2 + FLAT_N; i < WIN_N; i++) pw[i] = 2110 + 5 * i;
      play();  expect_win(0, 0, 1, 1 << C_FLAT, "FLAT_N iguales");
      to_run();
      // FLAT_N+2 iguales: 3 muestras marcadas
      win_ramp(2000, 10);
      for (int i = 1; i < 1 + FLAT_N + 2; i++) pw[i] = 2100;
      for (int i = 1 + FLAT_N + 2; i < WIN_N; i++) pw[i] = 2110 + 5 * i;
      play();  expect_win(0, 0, 3, 1 << C_FLAT, "FLAT_N+2 iguales");
      to_run();
    end
    // flatline largo (varias ventanas)
    for (int k = 0; k < FLAT_N + 2 * WIN_N; k++) send(2100);
    send_clean(WIN_N + RECOV_N);
    to_run();
    // un hueco en mitad de la racha la reinicia (la racha cuenta slots consecutivos)
    for (int k = 0; k < FLAT_N - 1; k++) send(2100);
    miss();
    for (int k = 0; k < FLAT_N - 1; k++) send(2100);
    send_clean(2 * WIN_N);
    to_run();
    // racha que se rompe en FLAT_N-1 y vuelve a empezar con otro valor
    for (int k = 0; k < FLAT_N - 1; k++) send(2100);
    for (int k = 0; k < FLAT_N - 1; k++) send(2105);
    send_clean(2 * WIN_N);
    // otra racha larga con otro valor
    to_run();
    for (int k = 0; k < FLAT_N + 2; k++) send(2300);
    send_clean(2 * WIN_N + RECOV_N);
    end_test();
  endtask

  // T10 -- duplicados (pulsos demasiado pronto) --------------------------------------------
  task automatic t_dup();
    begin_test("t10_duplicados");
    to_run();
    // pulso 1 ciclo despues de la muestra: duplicado -> marca el siguiente slot
    win_ramp(2000, 10);
    for (int i = 0; i < WIN_N; i++) begin
      if (i == 5) early(1);
      send(pw[i]);
    end
    expect_win(0, 0, 1, 1 << C_DUP, "duplicado a 1 ciclo");
    to_run();
    // pulso EXACTAMENTE en MIN_GAP: aun es duplicado
    win_ramp(2000, 10);
    for (int i = 0; i < WIN_N; i++) begin
      if (i == 7) early(MIN_GAP);
      send(pw[i]);
    end
    expect_win(0, 0, 1, 1 << C_DUP, "duplicado en MIN_GAP");
    to_run();
    // dos pulsos tempranos antes de un slot: UNA sola marca
    win_ramp(2000, 10);
    for (int i = 0; i < WIN_N; i++) begin
      if (i == 4) begin early(2); early(MIN_GAP - 1); end
      send(pw[i]);
    end
    expect_win(0, 0, 1, 1 << C_DUP, "dos duplicados, una marca");
    to_run();
    // duplicado seguido de un slot MISSING: la marca cae en el slot missing
    win_ramp(2000, 10);
    for (int i = 0; i < WIN_N; i++) begin
      if (i == 6) begin early(3); miss(); end
      else send(pw[i]);
    end
    expect_win(0, 0, 1, 1 << C_DUP, "duplicado antes de hueco");
    to_run();
    // pulso en MIN_GAP+1: ya NO es duplicado, es una muestra aceptada (periodo corto)
    send_at(MIN_GAP + 1, next_clean());
    send_clean(WIN_N + 1);
    end_test();
  endtask

  // T11 -- ADC parado (huecos consecutivos) --------------------------------------------
  task automatic t_stall();
    begin_test("t11_stall");
    to_run();
    // MISS_FAULT-1 huecos seguidos: ventana invalida por GAP pero SIN fallo duro
    send_clean(3);
    for (int i = 0; i < MISS_FAULT - 1; i++) miss();
    send_clean(WIN_N - 3 - (MISS_FAULT - 1));
    expect_win(0, 0, MISS_FAULT - 1, 1 << C_GAP, "MISS_FAULT-1 huecos");
    send_clean(WIN_N);
    expect_win(1, 0, 0, 0, "sin fallo duro: la siguiente ventana ya es valida");
    to_run();
    // MISS_FAULT huecos seguidos: fallo duro -> RECOV
    send_clean(3);
    for (int i = 0; i < MISS_FAULT; i++) miss();
    send_clean(WIN_N - 3 - MISS_FAULT);
    send_clean(3 * WIN_N + RECOV_N);
    to_run();
    // parada larga y recuperacion
    for (int i = 0; i < 3 * WIN_N + 5; i++) miss();
    send_clean(4 * WIN_N + RECOV_N);
    end_test();
  endtask

  // T12 -- fronteras de temporizacion ------------------------------------------------------
  task automatic t_timing();
    begin_test("t12_timing");
    // primera muestra tras el reset: aceptada de inmediato
    send_at(MIN_GAP + 2, next_clean());
    to_run();
    // ultimo instante aceptable (dt = TIMEOUT+1, coincide con el timeout: gana adc_valid)
    send_at(TIMEOUT + 1, next_clean());
    send_clean(2);
    // primer instante "tarde": el DUT declara el hueco un ciclo antes (ver miss_late)
    miss_late(0, 1, next_clean(), 0);
    send_clean(2);
    miss_late(0, 2, next_clean(), 0);
    send_clean(2);
    miss_late(0, PERIOD_CLKS / 2, next_clean(), 0);
    send_clean(2);
    // dos huecos y muestra tarde
    miss(); miss_late(0, 1, next_clean(), 0);
    send_clean(2);
    // jitter dentro de +-P/4 en todo el rango
    for (int j = -(PERIOD_CLKS / 4); j <= PERIOD_CLKS / 4; j++) send(next_clean(), 0, j);
    // jitter tras huecos
    for (int j = -(PERIOD_CLKS / 4); j <= PERIOD_CLKS / 4; j += 3) begin
      miss();
      send(next_clean(), 0, j);
    end
    send_clean(2 * WIN_N);
    end_test();
  endtask

  // T13 -- carrera de cierre de ventana con dos slots seguidos (FIX-1) --------------------
  // Un slot missing en la ULTIMA posicion y una muestra tardia en el ciclo
  // siguiente producen dos slot_stb consecutivos: el 2.o llega justo cuando se
  // cierra la ventana. En la v1 el cierre BORRABA los acumuladores que ese 2.o
  // slot acababa de actualizar.
  task automatic t_b2b_window_close();
    int f;
    begin_test("t13_slots_seguidos_en_cierre");
    // Variante 1: la muestra tardia lleva LEADOFF: la causa y el contador se perdian
    to_run();
    send_clean(WIN_N - 1);
    miss_late(0, 1, next_clean(), 1'b1);          // idx 11 = hueco, idx 0 (ventana nueva) = lead-off
    send_clean(WIN_N - 1);
    expect_win(0, 0, WIN_N, (1 << C_LEADOFF) | (1 << C_WARMUP), "v1: lead-off en el 1er slot tras cierre");
    to_run();
    // Variante 2: ventana VALIDA por error. La muestra tardia cae en el ultimo slot
    // de la recuperacion (marcada WARMUP). Si el cierre borra esa marca, el resto
    // de la ventana es limpio y sale win_valid=1 con una muestra no fiable.
    f = ((WIN_N - 1 - RECOV_N) % WIN_N + WIN_N) % WIN_N;
    send_clean(f);
    send(next_clean(), 1'b1);                     // fallo duro en idx f -> RECOV
    while (!(m_idx == WIN_N - 1 && m_wcnt == 1)) send(next_clean());
    if (!(m_st == S_RECOV && m_wcnt == 1)) tb_fatal($sformatf("t13: preparacion (st=%0d wcnt=%0d)", m_st, m_wcnt));
    miss_late(0, 1, next_clean(), 1'b0);          // idx 11 = hueco; idx 0 = ultimo slot de RECOV
    send_clean(WIN_N - 1);
    expect_win(0, 0, 1, 1 << C_WARMUP, "v2: marca WARMUP en el 1er slot tras cierre");
    send_clean(2 * WIN_N);
    end_test();
  endtask

  // T14 -- reset en cualquier fase -------------------------------------------------------------
  task automatic t_reset_phases();
    begin_test("t14_reset_en_cualquier_fase");
    // en calentamiento, a mitad de ventana
    send_clean(5);
    do_reset();
    send_clean(WARMUP_N + 3 * WIN_N);
    // en RUN, a mitad de ventana (la ventana parcial se descarta)
    to_run();  send_clean(7);
    do_reset(1);
    send_clean(WARMUP_N + 3 * WIN_N);
    // en RECOV
    to_run();  send(next_clean(), 1'b1);  send_clean(3);
    do_reset(2);
    send_clean(WARMUP_N + 3 * WIN_N);
    // con un duplicado pendiente
    to_run();  send_clean(2);  early(2);
    do_reset();
    send_clean(WARMUP_N + 3 * WIN_N);
    // reset con la ventana en vuelo por el pipeline: slot -> fin_stb -> win_stb
    // pre_edges=0: con slot_stb activo | 1: con fin_stb activo | 2: con win_stb recien publicado
    for (int pe = 0; pe <= 2; pe++) begin
      to_run();  send_clean(WIN_N - 1);  send(next_clean());
      do_reset(2, 1'b0, pe);
      send_clean(2 * WIN_N);
    end
    // reset con adc_valid activo
    to_run();  send_clean(4);
    do_reset(3, 1'b1);
    send_clean(WARMUP_N + 2 * WIN_N);
    // reset de 1 ciclo y reset doble
    to_run();  send_clean(3);
    do_reset(1);  do_reset(1);
    send_clean(WARMUP_N + 2 * WIN_N);
    // reset a mitad de hueco declarado (slot missing en vuelo)
    to_run();  send_clean(2);  miss();
    do_reset(2);
    send_clean(WARMUP_N + 2 * WIN_N);
    // reset en mitad de un flatline y de una racha de huecos
    to_run();  for (int k = 0; k < FLAT_N - 1; k++) send(2100);
    do_reset();  send_clean(2 * WIN_N);
    to_run();  miss(); miss();
    do_reset();  send_clean(2 * WIN_N);
    end_test();
  endtask

  // T15 -- aleatorio por episodios -----------------------------------------------------------------
  function automatic int clip_code(input int c);
    return (c < 0) ? 0 : (c > MAXCODE) ? MAXCODE : c;
  endfunction

  task automatic ep_normal(input int n);
    repeat (n) send(next_clean());
  endtask

  task automatic ep_sparse();
    int n = $urandom_range(80, 20);
    repeat (n) begin
      if ($urandom_range(99, 0) < 14) miss();
      else                            send(next_clean());
    end
  endtask

  task automatic ep_stall();
    int k = $urandom_range(MISS_FAULT + 3, 1);
    repeat (k) miss();
    send(next_clean());
  endtask

  task automatic ep_leadoff();
    int n = $urandom_range(RECOV_N + 8, 1);
    repeat (n) begin
      if ($urandom_range(9, 0) == 0) miss(1'b1);
      else                           send(next_clean(), 1'b1);
    end
    send_clean($urandom_range(2 * WIN_N, 1));
  endtask

  task automatic ep_sat();
    int sel = $urandom_range(5, 0);
    case (sel)
      0: send(MID + SAT_HI_I);
      1: send(MID + SAT_HI_I - 1);
      2: send(MID + SAT_LO_I);
      3: send(MID + SAT_LO_I + 1);
      4: send(MAXCODE);
      default: send(0);
    endcase
    send(next_clean());
  endtask

  task automatic ep_spike();
    int sgn = ($urandom_range(1, 0) == 0) ? 1 : -1;
    int dlt = SPIKE_TH + $urandom_range(3, 0) - 2;
    int c   = last_code + sgn * dlt;
    int back = last_code;
    if (c < 0 || c > MAXCODE) c = last_code - sgn * dlt;
    c = clip_code(c);
    send(c);
    if ($urandom_range(1, 0) == 0) send(back);
  endtask

  task automatic ep_flat();
    int n = $urandom_range(FLAT_N + 3, 2);
    int c = last_code;
    repeat (n) send(c);
  endtask

  task automatic ep_dup();
    int n = $urandom_range(2, 1);
    int k;
    for (int j = 0; j < n; j++) begin
      k = $urandom_range(MIN_GAP, 1);
      if (pend_miss == 0 && since < k) early(k);
    end
    if ($urandom_range(3, 0) == 0) miss();
    send(next_clean());
  endtask

  task automatic ep_jitter();
    int n = $urandom_range(30, 5);
    repeat (n) begin
      if ($urandom_range(7, 0) == 0) miss();
      send(next_clean(), 1'b0, $urandom_range(PERIOD_CLKS / 2, 0) - PERIOD_CLKS / 4);   // +-P/4
    end
  endtask

  task automatic ep_late();
    if ($urandom_range(2, 0) == 0) miss();
    miss_late($urandom_range(5, 0) == 0, $urandom_range(PERIOD_CLKS / 2, 1), next_clean(), $urandom_range(7, 0) == 0);
    send(next_clean());
  endtask

  task automatic ep_reset();
    do_reset($urandom_range(3, 1), $urandom_range(1, 0));
  endtask

  task automatic t_random(input int n_slots);
    int r, start;
    begin_test("t15_aleatorio");
    to_run();
    start = tot_slots;
    while (tot_slots - start < n_slots) begin
      r = $urandom_range(99, 0);
      if      (r < 26) ep_normal($urandom_range(40, 6));
      else if (r < 38) ep_sparse();
      else if (r < 44) ep_stall();
      else if (r < 50) ep_leadoff();
      else if (r < 56) ep_sat();
      else if (r < 64) ep_spike();
      else if (r < 70) ep_flat();
      else if (r < 78) ep_dup();
      else if (r < 86) ep_jitter();
      else if (r < 96) ep_late();
      else             ep_reset();
    end
    end_test();
  endtask

  // ============================================================================
  //  SECUENCIA PRINCIPAL
  // ============================================================================
  int nrand = 20000;
  int rnd_total_slots;

  initial begin
    void'($value$plusargs("NRAND=%d", nrand));
    model_reset();
    do_reset(4);

    if (SMOKE) begin
      t_smoke_real();
    end else begin
      if (selected("t01")) t_reset_and_dead_adc();
      if (selected("t02")) begin t_warmup(); t_first_sample_after_reset(); end
      if (selected("t03")) t_clean_and_codes();
      if (selected("t04")) t_interp_directed();
      if (selected("t05")) t_exhaustive_masks();
      if (selected("t06")) t_spike();
      if (selected("t07")) t_saturation();
      if (selected("t08")) t_leadoff();
      if (selected("t09")) t_flat();
      if (selected("t10")) t_dup();
      if (selected("t11")) t_stall();
      if (selected("t12")) t_timing();
      if (selected("t13")) t_b2b_window_close();
      if (selected("t14")) t_reset_phases();
      if (selected("t15")) begin
        // el aleatorio se reparte en varias rafagas: cada una arranca con reset
        for (int burst = 0; burst < 8; burst++) t_random(nrand / 8);
      end
    end

    drain(10);
    $display("");
    $display("[TB] ventanas comparadas por el scoreboard: %0d | chequeos totales: %0d", win_total, checks);
    $display("[TB] errores del testbench/scoreboard: %0d | violaciones SVA: %0d", errors, dut.u_chk.errors);
    if (errors == 0 && dut.u_chk.errors == 0 && win_total > 0) $display("RESULT: PASS");
    else                                                       $display("RESULT: FAIL");
    $finish;
  end

  // watchdog: si algo se cuelga, no simular eternamente
  initial begin
    #(64'd2_000_000_000);
    $display("[TB][FATAL] watchdog");
    $display("RESULT: FAIL (watchdog)");
    $finish;
  end
endmodule
