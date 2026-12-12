`timescale 1ns/1ps
// ============================================================================
// ecg_lpf.sv  --  Bloque 3: filtro paso bajo (40 Hz) sobre ventanas de 12 muestras
// ============================================================================
// FILTRO
//   Butterworth de 2.o orden, fc = 40 Hz, fs = 250 Hz (bilineal con prewarping; coeficientes de
//   model/gen_coeffs.py). H(z) = b0 (1 + 2 z^-1 + z^-2) / (1 + a1 z^-1 + a2 z^-2)
//   Ancho de banda de MONITORIZACION estandar (0,5..0,67 Hz a 40 Hz). Polos en |z| = 0,50.
//
// DIFERENCIAS CON EL PASO ALTO (ecg_hpf) -- y por que
//   * Los polos estan LEJOS de z = 1 (|z| = 0,5): el lazo no amplifica los redondeos (ganancia de
//     ruido ~1), no hace falta la forma "delta" y 14 bits fraccionarios dan error = solo el redondeo
//     de la salida (0,5 LSB).
//   * Memoria CORTA (0,5^10 ~ 1e-3: ~10 muestras < 12 de una ventana). Tras un hueco el estado
//     antiguo ya no sirve: no hay "puente" ni REPRIME_WIN. Cualquier ventana invalida descarta el
//     estado y la siguiente valida lo re-inicializa (prime).
//   * El requisito numerico clave es otro: ganancia en continua EXACTAMENTE 1. Se impone
//        4*B0 = 2^FR - NA1 + A2      (b0+b1+b2 = 1+a1+a2 con b1 = 2*b0, b2 = b0)
//     (se comprueba en elaboracion). Con eso el estado estacionario de una entrada constante x es un
//     punto fijo EXACTO de la aritmetica entera: un DC de x LSB sale como x LSB, sin deriva ni zona
//     muerta, y el prime es exacto. Los ceros en z = -1 tambien son exactos (b1 = 2 b0).
//
// ECUACIONES (forma transpuesta; x en LSB del ADC, y/z con escala 2^FR)
//     p   = x * B0
//     y   = p + z1
//     z1' = 2*p + z2 + round(NA1*y / 2^FR)        (NA1 = -a1 * 2^FR > 0)
//     z2' =   p      - round(A2 *y / 2^FR)        (A2  =  a2 * 2^FR > 0)
//     out = sat( round(y / 2^FR) )                (half-up; satura a OUT_W bits; el estado NO se satura)
//   PRIME (1.a muestra tras un descarte): se pone y = x0*2^FR, z1' = y - p, z2' = p - round(A2*y/2^FR)
//   (= estado estacionario de x0 constante), y out[0] = x0 exactamente.
//
// RECURSOS: UN multiplicador (ZW x CWID) compartido en el tiempo: 5 ciclos por muestra, 5*WIN_N+2 por ventana.
//   Para orden 4: instanciar DOS ecg_lpf en serie con los coeficientes de las secciones (gen_coeffs.py --q).
//
// CONTRATO DE INTERFAZ (identico al de ecg_hpf: se encadenan flt_* del HPF -> win_* de este bloque)
//   * win_data estable mientras el bloque esta ocupado (no se copia la ventana).
//   * Una ventana se ACEPTA si win_stb llega con el bloque libre. flt_stb sale exactamente
//     5*WIN_N + 2 ciclos despues del ciclo del win_stb aceptado; el bloque esta libre ese mismo ciclo.
//   * OVERRUN: win_stb con el bloque ocupado se descarta -> pulso flt_overrun un ciclo despues; la
//     ventana en curso sale invalida (y el filtro se re-inicializa en la siguiente valida).
//   * flt_data solo vale con flt_valid = 1, entre flt_stb y el siguiente win_stb aceptado.
//   * flt_primed = 1 si la ventana re-inicializo el filtro: sus primeras ~5 muestras asumen una
//     historia plana (x0 constante) y son aproximadas. flt_clip: alguna muestra se saturo.
// ============================================================================
module ecg_lpf #(
  parameter int DATA_W = 12,
  parameter int WIN_N  = 12,
  parameter int OUT_W  = DATA_W,
  parameter int FR     = 14,        // bits fraccionarios del estado Y de los coeficientes
  // fs = 250 Hz, fc = 40 Hz, FR = 14 (model/gen_coeffs.py)
  parameter int B0_C   = 2381,      // b0   * 2^FR
  parameter int NA1_C  = 10994,     // -a1  * 2^FR
  parameter int A2_C   = 4134       // a2   * 2^FR
)(
  input  logic                      clk,
  input  logic                      rst_n,
  // entrada (HPF)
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
  localparam int ZW    = DATA_W + 2 + FR;                       // cota teorica: sum|h| = 1,13 -> |y| < 2315 LSB
  localparam int CMAX  = (B0_C > NA1_C) ? ((B0_C > A2_C) ? B0_C : A2_C)
                                        : ((NA1_C > A2_C) ? NA1_C : A2_C);
  localparam int CWID  = $clog2(CMAX + 1) + 1;                  // coeficientes con signo
  localparam int PW    = ZW + CWID;
  localparam int IW    = (WIN_N > 1) ? $clog2(WIN_N) : 1;
  localparam logic signed [OUT_W-1:0] OUT_MAX = OUT_W'((1 << (OUT_W-1)) - 1);
  localparam logic signed [OUT_W-1:0] OUT_MIN = OUT_W'(-(1 << (OUT_W-1)));

  if (FR < 1) begin : g_chk_frac
    $error("FR debe ser >= 1");
  end
  if (OUT_W < DATA_W) begin : g_chk_outw_lo
    $error("OUT_W < DATA_W: la salida perderia el rango de entrada");
  end
  if (OUT_W > DATA_W + 1) begin : g_chk_outw_hi
    $error("OUT_W > DATA_W+1: sin sentido, la cota de ganancia pico es 1,13");
  end
  if (WIN_N < 2) begin : g_chk_win
    $error("WIN_N debe ser >= 2");
  end
  if (B0_C <= 0 || NA1_C <= 0 || A2_C <= 0) begin : g_chk_pos
    $error("B0, NA1 y A2 deben ser > 0 (paso bajo con polos reales o complejos con a1 < 0, a2 > 0)");
  end
  // GANANCIA EN CONTINUA EXACTAMENTE 1:  4*B0 = 2^FR - NA1 + A2
  if (4 * B0_C != (1 << FR) - NA1_C + A2_C) begin : g_chk_dc
    $error("ganancia en continua distinta de 1: se exige 4*B0 = 2^FR - NA1 + A2");
  end
  // Estabilidad (Jury, 2.o orden): A2 < 1 ; 1 + a1 + a2 > 0 ; 1 - a1 + a2 > 0
  if (A2_C >= (1 << FR)) begin : g_chk_stab1
    $error("polos inestables: A2 debe ser < 2^FR");
  end
  if ((1 << FR) - NA1_C + A2_C <= 0) begin : g_chk_stab2
    $error("polo en z=1 o fuera del circulo unidad: 2^FR - NA1 + A2 > 0");
  end
  if ((1 << FR) + NA1_C + A2_C <= 0) begin : g_chk_stab3
    $error("polo fuera del circulo unidad en z=-1");
  end

  // --------------------------------------------------------------------------
  // Estado del bloque
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {S_IDLE, S_P, S_Y, S_M1, S_M2, S_U, S_DONE} st_t;

  st_t                      st;
  logic [IW-1:0]            idx;
  logic                     primed;          // el estado del filtro es util (la ventana anterior fue valida)
  logic                     valid_q, prime_q, corrupt, clip_acc;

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
    x_sel = win_data[idx];
    case (st)
      S_P:     begin opa = ZW'(x_sel); opb = CWID'(B0_C);  end
      S_M1:    begin opa = y;          opb = CWID'(NA1_C); end
      default: begin opa = y;          opb = CWID'(A2_C);  end
    endcase
    prod       = opa * opb;
    prod_rnd_w = (prod + (PW'(1) <<< (FR-1))) >>> FR;    // redondeo half-up de 2^-FR
    prod_rnd   = prod_rnd_w[ZW-1:0];                     // los bits altos son extension de signo
  end

  // Salida de la muestra actual: redondeo half-up de y a entero y saturacion
  logic signed [ZW-1:0]    o_full;
  logic                    clip_hi, clip_lo, clip_now;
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
  //   Y : y  = p + z1           (1.a muestra tras "prime": y = x * 2^FR)
  //   M1: t1 = NA1*y >> FR
  //   M2: t2 = A2 *y >> FR
  //   U : actualiza z1,z2 ; escribe la salida   (1.a muestra tras "prime": z1' = y - p)
  // --------------------------------------------------------------------------
  wire do_prime = prime_q && (idx == '0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st <= S_IDLE; idx <= '0;
      primed <= 1'b0; valid_q <= 1'b0; prime_q <= 1'b0;
      corrupt <= 1'b0; clip_acc <= 1'b0;
      z1 <= '0; z2 <= '0; p <= '0; y <= '0; t1 <= '0; t2 <= '0;
      flt_stb <= 1'b0; flt_valid <= 1'b0; flt_primed <= 1'b0; flt_clip <= 1'b0;
      flt_overrun <= 1'b0;
      for (int i = 0; i < WIN_N; i++) flt_data[i] <= '0;
    end else begin
      flt_stb     <= 1'b0;
      flt_overrun <= 1'b0;
      // ventana que llega con el bloque ocupado: se descarta y la ventana en curso se da por corrupta.
      // (Si llega en S_DONE ya no hay nada que corromper: S_DONE lee el valor VIEJO de `corrupt`.)
      if (win_stb && (st != S_IDLE)) begin
        flt_overrun <= 1'b1;
        corrupt     <= 1'b1;
      end

      case (st)
        S_IDLE: if (win_stb) begin
          valid_q  <= win_valid;
          prime_q  <= win_valid && !primed;
          primed   <= win_valid;           // invalida => se descarta el estado (memoria < 1 ventana)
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
          if (do_prime) y <= ZW'(x_sel) <<< FR;
          else          y <= p + z1;
          st <= S_M1;
        end

        S_M1: begin t1 <= prod_rnd; st <= S_M2; end
        S_M2: begin t2 <= prod_rnd; st <= S_U;  end

        S_U: begin
          if (valid_q) begin
            z1 <= do_prime ? (y - p) : ((p <<< 1) + z2 + t1);
            z2 <= p - t2;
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
