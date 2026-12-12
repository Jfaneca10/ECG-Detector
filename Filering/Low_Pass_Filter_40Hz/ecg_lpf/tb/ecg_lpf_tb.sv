`timescale 1ns/1ps
// ============================================================================
// ecg_lpf_tb.sv -- Testbench autoverificable del filtro paso bajo 40 Hz (bloque 3)
// ============================================================================
// ARQUITECTURA (igual que el bloque 1 + ideas nuevas marcadas con [NUEVO])
//
//   TESTS ---> DRIVER (send / send_ovr / do_reset) ---> DUT ---> SCOREBOARD
//                 |                                               ^
//                 +--> MODELO DE REFERENCIA (m_window) -----------+
//                        * bit-exacto (enteros de 64 bits, escrito desde la ecuacion)
//                        * [NUEVO] "ideal": biquad en coma flotante de doble precision, forma
//                          directa (otra estructura que la transpuesta con prime exacto del RTL)
//   bind: ecg_lpf_checker (SVA)   ecg_lpf_cov (cobertura funcional)
//
// IDEAS CLAVE
//  1. TRES TIPOS DE ORACULO, cada uno atrapa fallos distintos:
//       * bit-exacto : caza cualquier cambio aritmetico (redondeo, anchos, signo, ...)
//       * ideal/real : caza errores de DISENO que el modelo bit-exacto heredaria si hubiera
//                      cometido yo el mismo error de algebra (p. ej. en el estado estacionario del prime)
//       * propiedades: respuesta en frecuencia (-3 dB en 40 Hz), ganancia en continua = 1 EXACTA,
//                      sin desbordamiento con la entrada de PEOR CASO (t_worst), SVA cada ciclo.
//  2. El estimulo SUPERA lo que el bloque 1 puede generar (saltos de 4095, ondas cuadradas...):
//     un bloque se verifica contra su especificacion, no contra lo que "seguro que le llega".
//  3. Overrun, reset en cada estado de la FSM y espaciado minimo: casos que en el chip casi
//     nunca ocurren (el bloque 1 separa ventanas 480000 ciclos) y por eso hay que forzarlos.
//
// PLUSARGS: +TEST=<texto> solo tests cuyo nombre lo contenga | +NRAND=<ventanas aleatorias>
// ============================================================================
module ecg_lpf_tb;

  // ---------------------------------------------------------------- parametros
  parameter int DATA_W      = 12;
  parameter int WIN_N       = 12;
  parameter int OUT_W       = 12;
  parameter int FR          = 14;
  parameter int B0_C        = 2381;
  parameter int NA1_C       = 10994;
  parameter int A2_C        = 4134;
  // Tolerancia |salida - ideal cuantizado|: 0,5 LSB del redondeo de salida + margen para el ruido interno.
  parameter real TOL_LSB    = 0.6;
  // Cota ABSOLUTA del error de |H| de los coeficientes cuantizados frente al Butterworth analitico (estatico).
  parameter real GAIN_TOL   = 2.0e-4;

  localparam int LAT  = 5 * WIN_N + 2;   // ciclos de win_stb a flt_stb (= espaciado minimo)
  localparam int XMAX = (1 << (DATA_W-1)) - 1;
  localparam int XMIN = -(1 << (DATA_W-1));
  localparam int OMAX = (1 << (OUT_W-1)) - 1;
  localparam int OMIN = -(1 << (OUT_W-1));

  // ---------------------------------------------------------------- DUT
  logic clk = 0;
  always #5 clk = ~clk;

  logic                      rst_n = 1;
  logic                      win_stb = 0;
  logic signed [DATA_W-1:0]  win_data [WIN_N];
  logic                      win_valid = 0;
  logic                      flt_stb, flt_valid, flt_primed, flt_clip, flt_overrun;
  logic signed [OUT_W-1:0]   flt_data [WIN_N];

  typedef logic signed [DATA_W-1:0] win_t [WIN_N];

  ecg_lpf #(.DATA_W(DATA_W), .WIN_N(WIN_N), .OUT_W(OUT_W), .FR(FR),
            .B0_C(B0_C), .NA1_C(NA1_C), .A2_C(A2_C)) dut (.*);

  bind ecg_lpf ecg_lpf_checker #(.DATA_W(DATA_W), .WIN_N(WIN_N), .OUT_W(OUT_W), .FR(FR)) u_chk (.*, .st(st));
  bind ecg_lpf ecg_lpf_cov     #(.DATA_W(DATA_W), .WIN_N(WIN_N), .OUT_W(OUT_W), .FR(FR)) u_cov (.*, .st(st));

`ifdef WAVES
  initial begin $dumpfile("waves.vcd"); $dumpvars(0, ecg_lpf_tb); end
`endif

  // ---------------------------------------------------------------- utilidades
  string cur_test = "init";
  int unsigned errors = 0, checks = 0, win_total = 0;

  function automatic void err(input string s);
    errors++;
    if (errors <= 40) $display("[TB][ERR][%s] t=%0t %s", cur_test, $time, s);
  endfunction

  function automatic int rnd(input int lo, input int hi);   // uniforme en [lo, hi]
    return lo + int'($urandom_range(hi - lo, 0));
  endfunction
  function automatic int clampx(input int v);
    return (v > XMAX) ? XMAX : (v < XMIN) ? XMIN : v;
  endfunction
  function automatic int rnd_r(input real v);                // real -> entero redondeado
    return (v >= 0.0) ? int'($floor(v + 0.5)) : -int'($floor(-v + 0.5));
  endfunction

  // ============================================================================
  //  MODELO DE REFERENCIA
  // ============================================================================
  // Politica (spec): memoria corta -> toda ventana invalida descarta el estado; la siguiente valida hace "prime".
  // Aritmetica bit-exacta con enteros de 64 bits.
  localparam longint LB0 = B0_C, LNA1 = NA1_C, LA2 = A2_C, LS = 64'd1 << FR;
  longint m_z1, m_z2;
  real    r_z1, r_z2;
  bit     m_primed;
  real    rb0, ra1, ra2;

  // Coeficientes del filtro "ideal": mismos valores CUANTIZADOS que el RTL pero doble precision y forma
  // directa transpuesta. |salida - ideal| mide solo el redondeo de punto fijo; el error de cuantizar los
  // coeficientes se comprueba aparte contra el Butterworth analitico (check_coeffs).
  initial begin
    rb0 = real'(B0_C) / real'(LS);
    ra1 = -real'(NA1_C) / real'(LS);
    ra2 =  real'(A2_C) / real'(LS);
  end

  // Chequeo ESTATICO: coeficientes cuantizados vs Butterworth analitico |H| = 1/sqrt(1+(tan(pi f/fs)/tan(pi fc/fs))^4)
  // y ganancia en continua EXACTAMENTE 1.
  task automatic check_coeffs();
    real fl [10] = '{0.5, 5.0, 10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 100.0, 124.0};
    real w, nr, ni, dr, di, mag_q, mag_a, kk, e, worst;
    worst = 0.0;
    for (int i = 0; i < 10; i++) begin
      w  = 6.283185307179586 * fl[i] / 250.0;
      nr = rb0 * (1.0 + 2.0 * $cos(w) + $cos(2.0 * w));        // b0 (1 + 2 z^-1 + z^-2), z^-1 = e^{-jw}
      ni = rb0 * (-2.0 * $sin(w) - $sin(2.0 * w));
      dr = 1.0 + ra1 * $cos(w) + ra2 * $cos(2.0 * w);
      di = -(ra1 * $sin(w) + ra2 * $sin(2.0 * w));
      mag_q = $sqrt((nr * nr + ni * ni) / (dr * dr + di * di));
      kk    = $tan(3.14159265358979323846 * fl[i] / 250.0) / $tan(3.14159265358979323846 * 40.0 / 250.0);
      mag_a = 1.0 / $sqrt(1.0 + kk * kk * kk * kk);
      e = mag_q - mag_a; if (e < 0.0) e = -e;
      if (e > worst) worst = e;
      checks++;
      if (e > GAIN_TOL) err($sformatf("coeficientes: a %0.1f Hz |H|=%0.6f vs analitico %0.6f (error %0.2e)", fl[i], mag_q, mag_a, e));
    end
    checks++;
    if (4 * LB0 != LS - LNA1 + LA2) err("coeficientes: ganancia en continua distinta de 1 (4*B0 != 2^FR - NA1 + A2)");
    $display("[TB] coeficientes cuantizados: error absoluto de |H| maximo vs Butterworth = %0.2e (cota %0.1e); DC exacta = 1", worst, GAIN_TOL);
  endtask

  function automatic longint rsh(input longint v, input int s);   // redondeo half-up, desplazamiento aritmetico
    return (v + (64'sd1 <<< (s - 1))) >>> s;
  endfunction

  // colas de resultados esperados (se aplanan WIN_N valores por ventana)
  bit      eq_valid [$];
  bit      eq_primed [$];
  bit      eq_clip [$];
  int      eq_out [$];
  real     eq_ideal [$];

  function automatic void m_reset();
    m_z1 = 0; m_z2 = 0; r_z1 = 0.0; r_z2 = 0.0; m_primed = 0;
    eq_valid.delete(); eq_primed.delete(); eq_clip.delete(); eq_out.delete(); eq_ideal.delete();
  endfunction

  // Una ventana ACEPTADA por el DUT. corrupt = overrun antes del estado final.
  function automatic void m_window(input bit valid, input win_t w, input bit corrupt);
    bit prime, clipacc;
    int x, o;
    longint p, y, t1, t2, nz1, nz2;
    real ry, rn1, rn2, ri;
    prime = valid && !m_primed;
    m_primed = valid;                           // invalida: se descarta el estado
    clipacc = 0;
    for (int i = 0; i < WIN_N; i++) begin
      if (!valid) begin
        eq_out.push_back(0); eq_ideal.push_back(0.0);   // don't care
        continue;
      end
      x = int'(w[i]);
      if (prime && i == 0) begin               // estacionario de x0 constante (y = x0 * 2^FR)
        m_z1 = longint'(x) * LS - longint'(x) * LB0;
        m_z2 = longint'(x) * LB0 - LA2 * longint'(x);
        r_z1 = x - rb0 * x;
        r_z2 = rb0 * x - ra2 * x;
      end
      // --- bit-exacto
      p  = longint'(x) * LB0;
      y  = p + m_z1;
      t1 = rsh(LNA1 * y, FR);
      t2 = rsh(LA2  * y, FR);
      nz1 = 2 * p + m_z2 + t1;
      nz2 = p - t2;
      // --- ideal (forma directa transpuesta, coeficientes sin redondear los productos)
      ry  = rb0 * x + r_z1;
      rn1 = 2.0 * rb0 * x - ra1 * ry + r_z2;
      rn2 =       rb0 * x - ra2 * ry;
      m_z1 = nz1; m_z2 = nz2; r_z1 = rn1; r_z2 = rn2;
      o  = int'(rsh(y, FR));
      if (o > OMAX) begin o = OMAX; clipacc = 1; end
      if (o < OMIN) begin o = OMIN; clipacc = 1; end
      ri = (ry > OMAX) ? real'(OMAX) : (ry < OMIN) ? real'(OMIN) : ry;
      eq_out.push_back(o);
      eq_ideal.push_back(ri);
    end
    if (corrupt) m_primed = 0;                 // estado dudoso: re-inicializar
    eq_valid.push_back(valid && !corrupt);
    eq_primed.push_back(valid && !corrupt && prime);
    eq_clip.push_back(valid && !corrupt && clipacc);
  endfunction

  // ============================================================================
  //  SCOREBOARD
  // ============================================================================
  bit  last_valid, last_primed, last_clip;
  real max_err = 0.0, sum_err2 = 0.0;
  int  err_n = 0;
  bit          capture = 0;                    // para la medida de respuesta en frecuencia
  int unsigned cap_from = 0, cap_cnt = 0;      // se capturan las ventanas cap_from+1 .. cap_from+cap_cnt
  real         cap_sum2 = 0.0;
  int          cap_n = 0;
  int unsigned ovr_inj = 0, ovr_seen = 0;

  always @(posedge clk) begin
    if (rst_n && flt_overrun) ovr_seen++;
    if (rst_n && flt_stb) begin
      bit ev, ep, ec;
      real d;
      if (eq_valid.size() == 0) begin
        err("flt_stb sin ventana esperada (salida espuria)");
      end else begin
        ev = eq_valid.pop_front(); ep = eq_primed.pop_front(); ec = eq_clip.pop_front();
        win_total++;
        checks += 3;
        if (flt_valid  !== ev) err($sformatf("flt_valid=%0b esperado %0b", flt_valid, ev));
        if (flt_primed !== ep) err($sformatf("flt_primed=%0b esperado %0b", flt_primed, ep));
        if (flt_clip   !== ec) err($sformatf("flt_clip=%0b esperado %0b", flt_clip, ec));
        last_valid = flt_valid; last_primed = flt_primed; last_clip = flt_clip;
        for (int i = 0; i < WIN_N; i++) begin
          int eo; real ei;
          eo = eq_out.pop_front(); ei = eq_ideal.pop_front();
          if (ev) begin                           // flt_data solo vale si flt_valid
            checks += 2;
            if (int'(flt_data[i]) != eo)
              err($sformatf("muestra %0d: salida=%0d esperado(bit-exacto)=%0d", i, flt_data[i], eo));
            d = real'(flt_data[i]) - ei; if (d < 0) d = -d;
            if (d > max_err) max_err = d;
            sum_err2 += d * d; err_n++;
            if (d > TOL_LSB) err($sformatf("muestra %0d: salida=%0d ideal=%f (|err|=%f > %f)", i, flt_data[i], ei, d, TOL_LSB));
            if (capture && win_total > cap_from && win_total <= cap_from + cap_cnt) begin cap_sum2 += real'(flt_data[i]) * real'(flt_data[i]); cap_n++; end
          end
        end
      end
    end
  end

  // ============================================================================
  //  DRIVER  (todas las tareas se llaman en un flanco de BAJADA y terminan en otro)
  // ============================================================================
  task automatic idle(input int n);
    repeat (n) @(negedge clk);
  endtask

  task automatic drain();                         // deja terminar la ventana en curso
    idle(LAT + 3);
  endtask

  // Una ventana: pulso de win_stb de 1 ciclo. spacing = ciclos hasta el siguiente pulso posible (>= LAT).
  task automatic send(input bit valid, input win_t w, input int spacing = LAT);
    win_data = w; win_valid = valid; win_stb = 1;
    m_window(valid, w, 1'b0);
    @(negedge clk);
    win_stb = 0;
    idle(spacing - 1);
  endtask

  // Ventana + pulsos de win_stb EXTRA (overrun) en los ciclos ks[] contados desde el ciclo del stb (1..LAT-1).
  // Cada pulso extra trae datos nuevos (w2): el bloque anterior "pisaria" la entrada, justo lo que
  // el contrato prohibe y lo que el filtro debe detectar.
  task automatic send_ovr(input bit valid, input win_t w, input int ks[$], input win_t w2, input bit valid2);
    bit corrupt;
    corrupt = 0;
    foreach (ks[i]) if (ks[i] <= 5 * WIN_N) corrupt = 1;
    m_window(valid, w, corrupt);
    win_data = w; win_valid = valid; win_stb = 1;
    begin   // pulsos DISTINTOS: dos ks iguales son un solo pulso (bug del TB que cazo la semilla 10)
      int uq[$];
      uq = ks.unique();
      ovr_inj += uq.size();
    end
    for (int j = 1; j < LAT; j++) begin
      @(negedge clk);
      win_stb = 0;
      foreach (ks[i]) if (ks[i] == j) begin win_data = w2; win_valid = valid2; win_stb = 1; end
    end
    @(negedge clk);
    win_stb = 0;
    drain();
  endtask

  // Reset ASINCRONO: cae en un instante arbitrario del ciclo (phase_ns) y se suelta sincronizado.
  task automatic do_reset(input int hold = 2, input int phase_ns = 0, input bit with_stb = 0);
    #(phase_ns);
    rst_n = 0;
    m_reset();
    ovr_seen = 0; ovr_inj = 0;
    if (with_stb) win_stb = 1;
    @(negedge clk);
    repeat (hold) @(negedge clk);
    win_stb = 0;
    rst_n = 1;
    @(negedge clk);
  endtask

  // ---------------------------------------------------------------- comprobaciones manuales
  task automatic expect_last(input bit v, input bit pr, input bit cl, input string what);
    drain();
    checks += 3;
    if (last_valid !== v)  err($sformatf("[%s] flt_valid=%0b, a mano esperaba %0b", what, last_valid, v));
    if (last_primed !== pr) err($sformatf("[%s] flt_primed=%0b, a mano esperaba %0b", what, last_primed, pr));
    if (last_clip !== cl)  err($sformatf("[%s] flt_clip=%0b, a mano esperaba %0b", what, last_clip, cl));
  endtask

  task automatic expect_data(input int idx, input int v, input string what);
    checks++;
    if (int'(flt_data[idx]) != v) err($sformatf("[%s] flt_data[%0d]=%0d, a mano esperaba %0d", what, idx, flt_data[idx], v));
  endtask

  task automatic check_ovr_count(input string what);
    drain();
    checks++;
    if (ovr_seen != ovr_inj) err($sformatf("[%s] pulsos flt_overrun=%0d, esperaba %0d", what, ovr_seen, ovr_inj));
  endtask

  // ---------------------------------------------------------------- generadores de ventanas
  int gcnt = 0;                                  // contador de muestra del ECG sintetico
  function automatic real gauss(input real x, input real m, input real s);
    return $exp(-0.5 * ((x - m) / s) * ((x - m) / s));
  endfunction
  function automatic int ecg_s(input int n);     // ECG sintetico (75 lpm, 250 Hz) + deriva + ruido
    real ph, v;
    ph = real'(n % 200);
    v  = -60.0 * gauss(ph, 38.0, 3.0) + 900.0 * gauss(ph, 44.0, 2.5) - 200.0 * gauss(ph, 50.0, 3.0)
         + 220.0 * gauss(ph, 110.0, 14.0) + 80.0 * gauss(ph, 10.0, 8.0);
    v += 250.0 * $sin(6.283185307 * 0.17 * real'(n) / 250.0) + 120.0 * $sin(6.283185307 * 0.05 * real'(n) / 250.0 + 1.0);
    v += real'(rnd(-6, 6));
    return clampx(int'(v));
  endfunction

  task automatic fill(input int v, output win_t w);
    for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(clampx(v));
  endtask

  task automatic gen_win(input int kind, output win_t w);
    int base, a, level;
    real f, amp, ph0;
    case (kind)
      0: for (int i = 0; i < WIN_N; i++) begin w[i] = DATA_W'(ecg_s(gcnt)); gcnt++; end
      1: for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(rnd(XMIN, XMAX));
      2: begin base = rnd(XMIN, XMAX); for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(clampx(base + rnd(-20, 20))); end
      3: begin level = rnd(XMIN, XMAX);
           for (int i = 0; i < WIN_N; i++) begin if (rnd(0, 3) == 0) level = rnd(XMIN, XMAX); w[i] = DATA_W'(level); end end
      4: begin base = rnd(-1500, 1500); a = rnd(-300, 300);
           for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(clampx(base + a * i)); end
      5: begin base = rnd(XMIN, XMAX); for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(base); end
      6: for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'((i % 2) ? XMIN : XMAX);
      default: begin
           f = 0.2 + 20.0 * real'($urandom_range(1000, 0)) / 1000.0; amp = real'(rnd(1, XMAX)); ph0 = real'(rnd(0, 6283)) / 1000.0;
           for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(clampx(rnd_r(amp * $sin(ph0 + 6.283185307 * f * real'(gcnt) / 250.0))));
           gcnt += WIN_N; end
    endcase
  endtask

  // ============================================================================
  //  TESTS
  // ============================================================================
  // t00: humo. Constante tras un reset: el filtro "se prepara" y la salida es EXACTAMENTE la entrada (DC = 1).
  task automatic t_smoke();
    win_t w;
    cur_test = "t00_smoke";
    do_reset();
    fill(1234, w);
    send(1, w);  send(1, w);  send(1, w);
    expect_last(1, 0, 0, "constante sin primed");
    for (int i = 0; i < WIN_N; i++) expect_data(i, 1234, "DC -> igual a la entrada");
    do_reset();
    send(1, w);
    expect_last(1, 1, 0, "1.a ventana tras reset: primed");
    for (int i = 0; i < WIN_N; i++) expect_data(i, 1234, "prime exacto: sale x0 desde la 1.a muestra");
  endtask

  // t01: valores "de oro" de un modelo bit-exacto INDEPENDIENTE en Python (model/lpf_study.py, FR=14):
  // ventana de ceros (prime en 0) y ventana de 1000 -> respuesta al escalon del Butterworth
  // (sobreimpulso 6 %: 1060 en la 5.a muestra) y vuelta EXACTA a 1000.
  task automatic t_golden();
    win_t w;
    int g1 [12] = '{145, 533, 903, 1052, 1060, 1027, 1003, 995, 996, 999, 1000, 1000};
    cur_test = "t01_golden";
    do_reset();
    fill(0, w);    send(1, w);
    fill(1000, w); send(1, w);
    expect_last(1, 0, 0, "escalon 1000");
    // los valores de oro son del diseno por defecto (FR=14); cfg2 usa otros coeficientes y redondeos
    if (FR == 14 && B0_C == 2381 && NA1_C == 10994 && A2_C == 4134)
      for (int i = 0; i < WIN_N; i++) if (i < 12) expect_data(i, g1[i], "valor de oro del escalon");
    for (int k = 0; k < 20; k++) send(1, w, LAT);
    expect_last(1, 0, 0, "tras 20 ventanas de DC");
    for (int i = 0; i < WIN_N; i++) expect_data(i, 1000, "sin zona muerta ni deriva: sale 1000 exacto");
    fill(-1000, w); for (int k = 0; k < 20; k++) send(1, w, LAT);
    expect_last(1, 0, 0, "escalon negativo");
    for (int i = 0; i < WIN_N; i++) expect_data(i, -1000, "-1000 exacto");
  endtask

  // t02: respuesta en frecuencia. |H| esperado = 1/sqrt(1+(tan(pi f/fs)/tan(pi fc/fs))^4), fc = 40 Hz.
  task automatic t_freq();
    int    fi, nwin_settle, nwin_meas;
    real   f, amp, h_exp, a_meas, ph, kk;
    win_t  w;
    real   freqs [9] = '{1.0, 5.0, 10.0, 20.0, 25.0, 40.0, 50.0, 60.0, 100.0};
    cur_test = "t02_freq";
    amp = 1500.0;
    for (fi = 0; fi < 9; fi++) begin
      f = freqs[fi];
      do_reset();
      ph = 0.0; capture = 1; cap_sum2 = 0.0; cap_n = 0;
      nwin_settle = 10;                                    // memoria ~10 muestras
      nwin_meas   = 250;                                   // 250 ventanas = 3000 muestras = 12*f periodos (entero para estas f)
      cap_from = win_total + nwin_settle; cap_cnt = nwin_meas;
      for (int k = 0; k < nwin_settle + nwin_meas; k++) begin
        for (int i = 0; i < WIN_N; i++) begin
          w[i] = DATA_W'(clampx(rnd_r(amp * $sin(6.283185307 * f * ph / 250.0))));
          ph = ph + 1.0;
        end
        send(1, w, LAT);
      end
      drain(); capture = 0;
      kk = $tan(3.14159265358979323846 * f / 250.0) / $tan(3.14159265358979323846 * 40.0 / 250.0);
      h_exp  = 1.0 / $sqrt(1.0 + kk * kk * kk * kk);
      a_meas = $sqrt(2.0 * cap_sum2 / real'(cap_n));
      checks++;
      $display("[t02] f=%6.1f Hz  |H| esperado=%0.4f  medido=%0.4f  (muestras: %0d)", f, h_exp, a_meas / amp, cap_n);
      if (a_meas < amp * h_exp * 0.995 - 1.0 || a_meas > amp * h_exp * 1.005 + 1.0)
        err($sformatf("respuesta en frecuencia a %0.1f Hz: medido %0.4f, esperado %0.4f", f, a_meas / amp, h_exp));
    end
  endtask

  // t03: politica de huecos (memoria corta): tras CUALQUIER ventana invalida el estado se descarta.
  task automatic t_policy();
    win_t w, junk;
    cur_test = "t03_policy";
    for (int g = 0; g <= 4; g++) begin
      do_reset();
      for (int k = 0; k < 6; k++) begin gen_win(0, w); send(1, w); end
      for (int k = 0; k < g; k++) begin gen_win(1, junk); send(0, junk); end
      gen_win(0, w); send(1, w);
      // a mano: con g = 0 NO hay prime; con g >= 1 SI (el estado se descarto en la 1.a invalida)
      expect_last(1, (g >= 1), 0, $sformatf("tras %0d invalidas", g));
      gen_win(0, w); send(1, w);
      expect_last(1, 0, 0, $sformatf("2.a valida tras %0d invalidas", g));
    end
    // sin estado antiguo: tras 1 invalida, una ventana CONSTANTE sale exacta desde la 1.a muestra
    // aunque antes hubiera una senal enorme (si quedara estado viejo, saldria un transitorio)
    for (int g = 1; g <= 3; g++) begin
      do_reset();
      gen_win(6, w); for (int k = 0; k < 4; k++) send(1, w);            // Nyquist a fondo de escala
      for (int k = 0; k < g; k++) begin gen_win(1, junk); send(0, junk); end
      fill(-321, w); send(1, w);
      expect_last(1, 1, 0, "sin estado antiguo");
      for (int i = 0; i < WIN_N; i++) expect_data(i, -321, "sin estado antiguo: constante exacta");
    end
    // invalidas tras reset: se ignoran y la 1.a valida hace prime
    do_reset();
    for (int k = 0; k < 4; k++) begin gen_win(1, junk); send(0, junk); end
    gen_win(0, w); send(1, w);
    expect_last(1, 1, 0, "valida tras invalidas sin estado");
    drain();
  endtask

  // t04: saturacion. El Butterworth tiene sobreimpulso (6 %): un escalon de 4095 satura por ENCIMA del fondo
  // de escala aunque la entrada no lo haga. Escalon en cada posicion de la ventana y barrido fino de la frontera.
  task automatic t_clip();
    win_t w;
    cur_test = "t04_clip";
    for (int pos = 0; pos < WIN_N; pos++) begin
      // hacia arriba
      do_reset(); fill(XMIN, w); send(1, w); send(1, w);
      for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'((i < pos) ? XMIN : XMAX);
      send(1, w);
      if (pos + 3 <= WIN_N - 1 && OUT_W == DATA_W) expect_last(1, 0, 1, $sformatf("escalon arriba en %0d (sobreimpulso satura)", pos));
      else drain();
      // hacia abajo
      do_reset(); fill(XMAX, w); send(1, w); send(1, w);
      for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'((i < pos) ? XMAX : XMIN);
      send(1, w);
      if (pos + 3 <= WIN_N - 1 && OUT_W == DATA_W) expect_last(1, 0, 1, $sformatf("escalon abajo en %0d (sobreimpulso satura)", pos));
      else drain();
    end
    // barrido de la frontera: el pico del sobreimpulso (x1,06 del escalon) cruza OMAX/OMIN.
    for (int d = 3800; d < 3900; d++) begin
      if (XMIN + d <= XMAX) begin
        do_reset(); fill(XMIN, w); send(1, w);
        fill(XMIN + d, w); send(1, w);
        drain();
      end
      if (XMAX - d >= XMIN) begin
        do_reset(); fill(XMAX, w); send(1, w);
        fill(XMAX - d, w); send(1, w);
        drain();
      end
    end
    // la saturacion es SOLO de salida: el estado no se satura y vuelve exacto al valor final
    do_reset(); fill(XMIN, w); send(1, w);
    fill(XMAX, w); for (int k = 0; k < 20; k++) send(1, w);
    expect_last(1, 0, 0, "tras el sobreimpulso");
    for (int i = 0; i < WIN_N; i++) expect_data(i, XMAX, "vuelve exacto a XMAX");
  endtask

  // t05: entrada de PEOR CASO para el desbordamiento: x[n] = max * signo(h[L-1-n]) (h = respuesta al impulso).
  // Maximiza |y[L-1]| = sum|h| * 2048 ~ 2315 LSB (1,13 x fondo de escala): el estado debe aguantarlo sin envolver.
  task automatic t_worst();
    real h [];
    real s1, s2, hv, xv;
    int  L;
    win_t w;
    cur_test = "t05_worst";
    L = (240 / WIN_N) * WIN_N;                // multiplo de WIN_N (el adversario debe quedar alineado); polos 0,5 -> sobra
    h = new[L];
    s1 = 0.0; s2 = 0.0;
    for (int n = 0; n < L; n++) begin          // respuesta al impulso del filtro ideal (prime en 0: z = 0)
      xv = (n == 0) ? 1.0 : 0.0;
      hv = rb0 * xv + s1;
      s1 = 2.0 * rb0 * xv - ra1 * hv + s2;
      s2 =       rb0 * xv - ra2 * hv;
      h[n] = hv;
    end
    for (int pol = 0; pol < 2; pol++) begin
      do_reset(); fill(0, w); send(1, w);       // estado inicial nulo
      for (int k = 0; k < L / WIN_N; k++) begin
        for (int i = 0; i < WIN_N; i++) begin
          int n; n = k * WIN_N + i;
          w[i] = DATA_W'((h[L-1-n] >= 0.0) == (pol == 0) ? XMAX : XMIN);
        end
        send(1, w, LAT);
      end
      drain();
      if (pol == 0 && OUT_W == DATA_W) expect_last(1, 0, 1, "peor caso: satura de salida");
    end
  endtask

  // t06: extremos y patrones: ceros, +/-fondo de escala alternando, rampas, cuadradas de varios periodos.
  task automatic t_patterns();
    win_t w;
    cur_test = "t06_patterns";
    do_reset();
    fill(0, w); send(1, w); send(1, w);
    gen_win(6, w); for (int k = 0; k < 20; k++) send(1, w);          // Nyquist a fondo de escala
    for (int per = 1; per <= 40; per += 3) begin                       // cuadradas de periodo 2*per muestras
      for (int k = 0; k < 20; k++) begin
        for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'((((k * WIN_N + i) / per) % 2) ? XMIN : XMAX);
        send(1, w);
      end
    end
    for (int s = -300; s <= 300; s += 100) begin                       // rampas
      for (int k = 0; k < 10; k++) begin
        for (int i = 0; i < WIN_N; i++) w[i] = DATA_W'(clampx(s * (k * WIN_N + i) / 20));
        send(1, w);
      end
    end
  endtask

  // t07: OVERRUN en cada ciclo posible de la ventana. k = 1..5N corrompe; k = 5N+1 (S_DONE) es inocuo.
  task automatic t_overrun();
    win_t w, w2, w3;
    int ks[$];
    cur_test = "t07_overrun";
    for (int k = 1; k <= LAT - 1; k++) begin
      do_reset();
      gen_win(0, w);  send(1, w);  gen_win(0, w); send(1, w);        // filtro ya inicializado
      gen_win(0, w);  gen_win(1, w2);
      ks.delete(); ks.push_back(k);
      send_ovr(1, w, ks, w2, 1);
      expect_last((k > 5 * WIN_N), 0, 0, $sformatf("overrun en el ciclo %0d", k));
      check_ovr_count("overrun");
      gen_win(0, w3); send(1, w3);
      // tras una ventana corrupta el filtro se re-inicializa en la siguiente valida
      expect_last(1, (k <= 5 * WIN_N), 0, $sformatf("ventana tras overrun en %0d", k));
    end
    // overrun mientras se procesa una ventana INVALIDA, y varios overruns en la misma ventana
    for (int k = 1; k <= LAT - 1; k += 7) begin
      do_reset();
      gen_win(0, w); send(1, w); send(1, w);
      gen_win(1, w); gen_win(1, w2);
      ks.delete(); ks.push_back(k);
      send_ovr(0, w, ks, w2, 0);
      expect_last(0, 0, 0, "overrun en ventana invalida");
      gen_win(0, w3); send(1, w3);
    end
    do_reset();
    gen_win(0, w); send(1, w); send(1, w);
    gen_win(0, w); gen_win(1, w2);
    ks.delete(); ks.push_back(3); ks.push_back(4); ks.push_back(30); ks.push_back(LAT - 1);
    send_ovr(1, w, ks, w2, 1);
    expect_last(0, 0, 0, "4 overruns en la misma ventana");
    check_ovr_count("4 overruns");
    gen_win(0, w3); send(1, w3); expect_last(1, 1, 0, "tras 4 overruns");
  endtask

  // t08: reset asincrono en CADA ciclo de la ventana, con fase aleatoria dentro del ciclo.
  task automatic t_reset();
    win_t w;
    cur_test = "t08_reset";
    for (int k = 0; k <= LAT + 2; k++) begin
      do_reset();
      gen_win(0, w); send(1, w); send(1, w);                           // filtro con estado
      gen_win(0, w);
      win_data = w; win_valid = 1; win_stb = 1; m_window(1, w, 1'b0);
      @(negedge clk); win_stb = 0;
      idle(k);                                                         // reset k ciclos despues del stb
      do_reset(1 + (k % 3), rnd(0, 9), (k % 4) == 0);
      // tras el reset: ningun flt_stb pendiente, y la 1.a ventana re-inicializa
      gen_win(0, w); send(1, w);
      expect_last(1, 1, 0, $sformatf("1.a ventana tras reset en el ciclo %0d", k));
    end
    // reset largo con win_stb activo todo el rato
    do_reset(50, 3, 1);
    gen_win(0, w); send(1, w);
    expect_last(1, 1, 0, "reset largo");
  endtask

  // t09: espaciado: minimo (stb de salida y entrada en el mismo ciclo), +1, +2... y largo.
  task automatic t_spacing();
    win_t w;
    cur_test = "t09_spacing";
    do_reset();
    for (int sp = LAT; sp <= LAT + 6; sp++) for (int k = 0; k < 12; k++) begin gen_win(0, w); send(1, w, sp); end
    for (int k = 0; k < 200; k++) begin gen_win(0, w); send(1, w, LAT); end
    gen_win(0, w); send(1, w, 3000);
    gen_win(0, w); send(1, w, LAT);
    drain();
    check_ovr_count("espaciado minimo: sin overrun");
  endtask

  // t10: exhaustivo en la entrada. Para TODOS los valores v de 12 bits:
  //   (a) ventana invalida y luego ventana constante v -> prime en v -> las 12 salidas valen EXACTAMENTE v
  //       (ganancia DC = 1 exacta y prime exacto: comprobado a mano, no solo contra el modelo)
  //   (b) ventana de 0 (prime en 0) y luego constante v -> respuesta al escalon, bit-exacta vs modelo
  task automatic t_exhaustive();
    win_t w, junk;
    int order [$];
    cur_test = "t10_exhaustive";
    for (int v = XMIN; v <= XMAX; v++) order.push_back(v);
    order.shuffle();
    do_reset();
    foreach (order[j]) begin
      int v; v = order[j];
      gen_win(1, junk); send(0, junk, LAT);
      fill(v, w); send(1, w, LAT);                                     // (a) prime en v
      idle(2);
      for (int i = 0; i < WIN_N; i++) expect_data(i, v, "DC exacta para todo v");
      gen_win(1, junk); send(0, junk, LAT);
      fill(0, w); send(1, w, LAT);                                     // (b) escalon desde 0
      fill(v, w); send(1, w, LAT);
    end
    drain();
  endtask

  // t11: aleatorio por episodios: tipos de ventana, rafagas de invalidas, espaciados, overruns y resets.
  task automatic t_random(input int nwin);
    win_t w, w2;
    int kind, spacing, burst;
    int ks[$];
    bit v;
    cur_test = "t11_random";
    do_reset();
    burst = 0;
    for (int n = 0; n < nwin; n++) begin
      if (burst == 0 && rnd(0, 99) < 8) burst = rnd(1, 4);
      v = (burst == 0);
      if (burst > 0) burst--;
      kind = (rnd(0, 99) < 55) ? 0 : rnd(1, 7);
      gen_win(kind, w);
      spacing = (rnd(0, 9) < 6) ? LAT : (rnd(0, 9) < 8) ? LAT + rnd(1, 40) : rnd(300, 1200);
      if (rnd(0, 99) < 3) begin                                          // overrun
        gen_win(rnd(0, 7), w2);
        ks.delete(); ks.push_back(rnd(1, LAT - 1));
        if (rnd(0, 3) == 0) ks.push_back(rnd(1, LAT - 1));
        send_ovr(v, w, ks, w2, rnd(0, 1));
      end else if (rnd(0, 999) < 4) begin                                // reset en reposo
        do_reset(rnd(1, 4), rnd(0, 9), rnd(0, 1));
      end else begin
        send(v, w, spacing);
      end
    end
    drain();
    check_ovr_count("aleatorio");
  endtask

  // ============================================================================
  //  PRINCIPAL
  // ============================================================================
  string tsel;
  int    nrand;

  function automatic bit selected(input string name);
    if (tsel == "") return 1;
    for (int i = 0; i + tsel.len() <= name.len(); i++) if (name.substr(i, i + tsel.len() - 1) == tsel) return 1;
    return 0;
  endfunction

  // +FAILFAST: termina en cuanto hay el primer error (lo usa mutants.py para ir mas rapido)
  bit failfast = 0;
  always @(posedge clk) if (failfast && (errors > 0 || dut.u_chk.errors > 0)) begin
    $display("[TB] primer fallo -> fin (FAILFAST)");
    $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    failfast = ($test$plusargs("FAILFAST") != 0);
    nrand = 6000;
    tsel = "";
    void'($value$plusargs("TEST=%s", tsel));
    void'($value$plusargs("NRAND=%d", nrand));
    for (int i = 0; i < WIN_N; i++) win_data[i] = '0;
    m_reset();
    #1 check_coeffs();
    rst_n = 1;
    #3 rst_n = 0;                             // reset inicial asincrono
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    if (selected("t00")) t_smoke();
    if (selected("t01")) t_golden();
    if (selected("t02")) t_freq();
    if (selected("t03")) t_policy();
    if (selected("t04")) t_clip();
    if (selected("t05")) t_worst();
    if (selected("t06")) t_patterns();
    if (selected("t07")) t_overrun();
    if (selected("t08")) t_reset();
    if (selected("t09")) t_spacing();
    if (selected("t10")) t_exhaustive();
    if (selected("t11")) for (int b = 0; b < 6; b++) t_random(nrand / 6);

    drain();
    $display("");
    $display("[TB] ventanas comparadas por el scoreboard: %0d | chequeos totales: %0d", win_total, checks);
    $display("[TB] error maximo vs filtro IDEAL: %0.3f LSB | rms: %0.3f LSB (%0d muestras)",
             max_err, (err_n > 0) ? $sqrt(sum_err2 / real'(err_n)) : 0.0, err_n);
    $display("[TB] errores del testbench/scoreboard: %0d | violaciones SVA: %0d", errors, dut.u_chk.errors);
    if (errors == 0 && dut.u_chk.errors == 0 && win_total > 0) $display("RESULT: PASS");
    else                                                       $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #(64'd4_000_000_000);
    $display("[TB][FATAL] watchdog");
    $display("RESULT: FAIL (watchdog)");
    $finish;
  end
endmodule
