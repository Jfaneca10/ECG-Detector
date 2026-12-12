`timescale 1ns/1ps
// ============================================================================
// ecg_hpf.sv  --  Bloque 2: filtro paso alto (linea base) sobre ventanas de 12 muestras
// ============================================================================
// FILTRO
//   Butterworth de 2.o orden, fc = 0,5 Hz, fs = 250 Hz (transformada bilineal con
//   prewarping; coeficientes de model/gen_coeffs.py). H(z) = b0 (1 - 2z^-1 + z^-2) / A(z)
//   con b1 = -2*b0 y b2 = b0 EXACTOS  =>  ganancia en continua EXACTAMENTE 0 aunque los
//   coeficientes esten cuantizados.
//
// FORMA "DELTA" (la que hace viable el punto fijo)
//   Los polos estan muy cerca de z = 1 (a1 = -1.982, a2 = 0.982) y 1/A(1) = 6389: cualquier
//   error de redondeo dentro del lazo se amplifica x6389 en continua. Por eso:
//     * se escribe a1 = -2 + d1,  a2 = 1 - e2  (d1, e2 ~ 0.0178: coeficientes PEQUENOS,
//       con CD bits fraccionarios tienen mucha mas precision relativa que a1, a2);
//     * el estado lleva FR bits fraccionarios y los productos se redondean (no se truncan);
//     * la salida se redondea UNA vez al final (el lazo realimenta y sin redondear).
//   Ecuaciones (todo entero con signo; x en LSB del ADC, y/z con escala 2^FR):
//        p   = x * B0                      (escala 2^FR directamente)
//        y   = p + z1
//        z1' = 2*z1 + z2 - round(D1*y / 2^CD)
//        z2' =  -z1      + round(E2*y / 2^CD)
//        out = sat( round(y / 2^FR) )      (redondeo "half up"; satura a OUT_W bits)
//   Demostracion: las ecuaciones del biquad transpuesto z1' = b1 x - a1 y + z2 ;
//   z2' = b2 x - a2 y, con b1 = -2p, b2 = p, a1 = -2+d1, a2 = 1-e2 e y = p + z1 dan las de arriba.
//
// RECURSOS: UN SOLO multiplicador (ZW x CWID bits) compartido en el tiempo: 5 ciclos por
//   muestra, 5*WIN_N + 2 ciclos por ventana (62). Con PERIOD_CLKS = 40000 sobra 99,9 % del tiempo
//   (se podria usar un multiplicador serie bit a bit con el mismo comportamiento).
//
// CONTRATO DE INTERFAZ (lo que el testbench verifica)
//   * win_stb/win_data/win_valid vienen del bloque 1. win_data DEBE mantenerse estable mientras
//     el bloque esta ocupado (no se copia la ventana: ahorra 144 biestables). El bloque 1 lo cumple
//     (sus salidas se mantienen hasta la ventana siguiente, separada 12*PERIOD_CLKS ciclos).
//   * Una ventana se ACEPTA si win_stb llega con el bloque libre. flt_stb sale exactamente
//     5*WIN_N + 2 ciclos despues del ciclo del win_stb aceptado. El bloque queda libre en el
//     mismo ciclo en el que flt_stb esta a 1 (se puede aceptar otra ventana en ese ciclo).
//   * OVERRUN: win_stb con el bloque ocupado se descarta y genera un pulso flt_overrun un ciclo
//     despues. Si llega antes del estado final (S_DONE) la ventana en curso se da por corrupta:
//     sale con flt_valid = 0 y el filtro se re-inicializa en la siguiente ventana valida.
//   * flt_data solo es significativo con flt_valid = 1, entre flt_stb y el siguiente win_stb
//     aceptado (despues se va sobrescribiendo muestra a muestra).
//   * flt_clip: alguna muestra de la ventana se saturo a OUT_W bits (el estado NO se satura).
//
// POLITICA DE HUECOS (ventanas invalidas del bloque 1)  -- el filtro tiene memoria larga
//   (tau = 0,3 s) y el hueco temporal de 12 muestras (48 ms) no debe romper la continuidad:
//     * valida, filtro "inicializado"      -> se filtra normal.
//     * invalida (hasta REPRIME_WIN-1 seguidas) -> "puente": se alimenta el filtro con la
//       ultima muestra buena repetida, de modo que el estado sigue la linea base.
//     * invalida y ya van REPRIME_WIN-1 o mas -> se congela el estado (no se actualiza).
//     * valida tras >= REPRIME_WIN invalidas seguidas, tras el reset o tras un overrun
//       -> RE-INICIALIZACION ("prime"): el estado se carga con el estacionario de la primera
//       muestra (z1 = -p, z2 = p), asi no hay transitorio de arranque y out[0] = 0.
//     flt_primed = 1 en la ventana que re-inicializo el filtro (la linea base aun no se ha
//     "aprendido": el consumidor puede ignorar ese primer latido).
// ============================================================================
module ecg_hpf #(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int OUT_W       = DATA_W,   // satura la salida (12 = mismo ancho que la entrada)
  parameter int FR          = 14,       // bits fraccionarios del estado
  parameter int CD          = 20,       // bits fraccionarios de D1 y E2
  // Coeficientes para fs = 250 Hz, fc = 0,5 Hz, FR = 14, CD = 20 (model/gen_coeffs.py)
  parameter int B0_C        = 16239,    // round(b0 * 2^FR)
  parameter int D1_C        = 18634,    // round((2 + a1) * 2^CD)
  parameter int E2_C        = 18470,    // round((1 - a2) * 2^CD)
  parameter int REPRIME_WIN = 4         // ventanas invalidas seguidas que hacen perder el estado
)(
  input  logic                      clk,
  input  logic                      rst_n,
  // entrada (bloque 1)
  input  logic                      win_stb,
  input  logic signed [DATA_W-1:0]  win_data [WIN_N],
  input  logic                      win_valid,
  // salida
  output logic                      flt_stb,
  output logic signed [OUT_W-1:0]   flt_data [WIN_N],
  output logic                      flt_valid,
  output logic                      flt_primed,
  output logic                      flt_clip,
  output logic                      flt_overrun
);

  // --------------------------------------------------------------------------
  // Anchos y comprobaciones de parametros (error de elaboracion)
  // --------------------------------------------------------------------------
  localparam int ZW    = DATA_W + 3 + FR;                       // y, z1, z2 (cota teorica: 28 b)
  localparam int CMAX  = (B0_C > D1_C) ? ((B0_C > E2_C) ? B0_C : E2_C)
                                       : ((D1_C > E2_C) ? D1_C : E2_C);
  localparam int CWID  = $clog2(CMAX + 1) + 1;                  // coeficientes con signo
  localparam int PW    = ZW + CWID;                             // producto completo
  localparam int IW    = (WIN_N > 1) ? $clog2(WIN_N) : 1;
  localparam int GW    = $clog2(REPRIME_WIN + 1);
  localparam logic signed [OUT_W-1:0] OUT_MAX = OUT_W'((1 << (OUT_W-1)) - 1);
  localparam logic signed [OUT_W-1:0] OUT_MIN = OUT_W'(-(1 << (OUT_W-1)));

  if (REPRIME_WIN < 1) begin : g_chk_reprime
    $error("REPRIME_WIN debe ser >= 1");
  end
  if (FR < 1 || CD < 1) begin : g_chk_frac
    $error("FR y CD deben ser >= 1");
  end
  if (OUT_W < DATA_W) begin : g_chk_outw_lo
    $error("OUT_W < DATA_W: la salida perderia el rango de entrada");
  end
  if (OUT_W > DATA_W + 2) begin : g_chk_outw_hi
    $error("OUT_W > DATA_W+2: sin sentido, la cota de ganancia pico es 2.42");
  end
  if (WIN_N < 2) begin : g_chk_win
    $error("WIN_N debe ser >= 2");
  end
  // Estabilidad (Jury, 2.o orden): A(1) = (D1-E2)/2^CD > 0 ; A(-1) = 4 - (D1+E2)/2^CD > 0 ; E2 > 0
  if (E2_C <= 0 || D1_C <= E2_C) begin : g_chk_stab1
    $error("polos inestables o en el circulo unidad: se exige 0 < E2 < D1");
  end
  if ((D1_C + E2_C) >= (4 << CD)) begin : g_chk_stab2
    $error("polos fuera del circulo unidad: D1+E2 < 4*2^CD");
  end
  if (B0_C <= 0) begin : g_chk_b0
    $error("B0 debe ser > 0");
  end

  // --------------------------------------------------------------------------
  // Estado del bloque
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {S_IDLE, S_P, S_Y, S_M1, S_M2, S_U, S_DONE} st_t;
  typedef enum logic [1:0] {M_SKIP, M_BRIDGE, M_REAL} mode_t;

  st_t                      st;
  mode_t                    mode_q;
  logic [IW-1:0]            idx;
  logic                     primed;          // el estado del filtro es util
  logic [GW-1:0]            gap_cnt;         // ventanas invalidas seguidas (satura en REPRIME_WIN)
  logic                     valid_q, prime_q, corrupt, clip_acc;
  logic signed [DATA_W-1:0] x_last;          // ultima muestra buena (para el puente)

  logic signed [ZW-1:0]     z1, z2, p, y, t1, t2;

  // --------------------------------------------------------------------------
  // Multiplicador unico compartido
  // --------------------------------------------------------------------------
  logic signed [DATA_W-1:0] x_sel;
  logic signed [ZW-1:0]     opa;
  logic signed [CWID-1:0]   opb;
  /* verilator lint_off UNUSEDSIGNAL */   // bits altos de prod_rnd_w: extension de signo (sin desbordamiento, ver cota de y)
  logic signed [PW-1:0]     prod, prod_rnd_w;
  /* verilator lint_on UNUSEDSIGNAL */
  logic signed [ZW-1:0]     prod_rnd;

  always_comb begin
    x_sel = (mode_q == M_BRIDGE) ? x_last : win_data[idx];
    case (st)
      S_P:     begin opa = ZW'(x_sel); opb = CWID'(B0_C); end
      S_M1:    begin opa = y;          opb = CWID'(D1_C); end
      default: begin opa = y;          opb = CWID'(E2_C); end
    endcase
    prod     = opa * opb;
    prod_rnd_w = (prod + (PW'(1) <<< (CD-1))) >>> CD;    // redondeo half-up de 2^-CD
    prod_rnd   = prod_rnd_w[ZW-1:0];                     // los bits altos son extension de signo
  end

  // Salida de la muestra actual: redondeo half-up de y a entero y saturacion
  logic signed [ZW-1:0]  o_full;
  logic                  clip_hi, clip_lo, clip_now;
  logic signed [OUT_W-1:0] o_sat;
  always_comb begin
    o_full   = (y + (ZW'(1) <<< (FR-1))) >>> FR;
    clip_hi  = (o_full > ZW'(OUT_MAX));
    clip_lo  = (o_full < ZW'(OUT_MIN));
    clip_now = clip_hi | clip_lo;
    o_sat    = clip_hi ? OUT_MAX : clip_lo ? OUT_MIN : OUT_W'(o_full);
  end

  // --------------------------------------------------------------------------
  // Secuenciador (5 ciclos por muestra)
  //   P : p  = x * B0
  //   Y : y  = p + z1           (en la 1.a muestra tras "prime": z1=-p, z2=p, y=0)
  //   M1: t1 = D1*y >> CD
  //   M2: t2 = E2*y >> CD
  //   U : actualiza z1,z2 ; escribe la salida
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st <= S_IDLE; mode_q <= M_SKIP; idx <= '0;
      primed <= 1'b0; gap_cnt <= '0; valid_q <= 1'b0; prime_q <= 1'b0;
      corrupt <= 1'b0; clip_acc <= 1'b0; x_last <= '0;
      z1 <= '0; z2 <= '0; p <= '0; y <= '0; t1 <= '0; t2 <= '0;
      flt_stb <= 1'b0; flt_valid <= 1'b0; flt_primed <= 1'b0; flt_clip <= 1'b0;
      flt_overrun <= 1'b0;
      for (int i = 0; i < WIN_N; i++) flt_data[i] <= '0;
    end else begin
      flt_stb     <= 1'b0;
      flt_overrun <= 1'b0;
      // ventana que llega con el bloque ocupado: se descarta y la ventana en curso se da por corrupta.
      // (Si llega en S_DONE ya no hay nada que corromper: S_DONE lee el valor VIEJO de `corrupt` y
      //  el siguiente accept lo borra; no hace falta una guarda `st != S_DONE`.)
      if (win_stb && (st != S_IDLE)) begin
        flt_overrun <= 1'b1;
        corrupt     <= 1'b1;
      end

      case (st)
        S_IDLE: if (win_stb) begin
          valid_q  <= win_valid;
          prime_q  <= win_valid && (!primed || (gap_cnt >= GW'(REPRIME_WIN)));
          mode_q   <= win_valid ? M_REAL
                    : (primed && (gap_cnt < GW'(REPRIME_WIN - 1))) ? M_BRIDGE : M_SKIP;
          if (win_valid) begin
            primed  <= 1'b1;
            gap_cnt <= '0;
            x_last  <= win_data[WIN_N-1];
          end else if (gap_cnt != GW'(REPRIME_WIN)) begin
            gap_cnt <= gap_cnt + 1'b1;
          end
          corrupt  <= 1'b0;
          clip_acc <= 1'b0;
          idx      <= '0;
          st       <= S_P;
        end

        S_P: begin
          p  <= prod[ZW-1:0];
          st <= S_Y;
        end

        S_Y: begin
          if (prime_q && (idx == '0)) begin
            z1 <= -p;  z2 <= p;  y <= '0;
          end else begin
            y  <= p + z1;
          end
          st <= S_M1;
        end

        S_M1: begin t1 <= prod_rnd; st <= S_M2; end
        S_M2: begin t2 <= prod_rnd; st <= S_U;  end

        S_U: begin
          if (mode_q != M_SKIP) begin
            z1 <= (z1 <<< 1) + z2 - t1;
            z2 <= t2 - z1;
          end
          if (mode_q == M_REAL) begin
            flt_data[idx] <= o_sat;
            clip_acc      <= clip_acc | clip_now;
          end
          if (idx == IW'(WIN_N - 1)) st <= S_DONE;
          else begin idx <= idx + 1'b1; st <= S_P; end
        end

        S_DONE: begin
          flt_stb    <= 1'b1;
          flt_valid  <= valid_q && !corrupt;
          flt_primed <= valid_q && !corrupt && prime_q;
          flt_clip   <= valid_q && !corrupt && clip_acc;
          if (corrupt) primed <= 1'b0;            // estado dudoso: re-inicializar
          st <= S_IDLE;
        end

        default: st <= S_IDLE;                    // estado ilegal: reiniciar la FSM
      endcase
    end
  end

endmodule
