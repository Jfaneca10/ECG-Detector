`timescale 1ns/1ps
// ============================================================================
// ecg_hpf_checker.sv  --  Aserciones (SVA) del filtro paso alto
// ============================================================================
// Se acopla con `bind` (ver ecg_hpf_tb.sv). Mismo estilo que ecg_val_checker.sv:
// solo |-> |=> $past $stable cover property (sin ##N), para que corra en Verilator 5.020.
//
// LECCION NUEVA respecto al bloque 1: aqui hay una asercion de CONTRATO DE ENTRADA
// (a_in_stable): no comprueba al DUT sino que el que lo maneja cumple su parte.
// En un proyecto real seria un `assume` (formal) o una asercion en la interfaz del
// bloque anterior. Si salta, el culpable es el estimulo/el bloque 1, no este modulo.
// ============================================================================
module ecg_hpf_checker #(
  parameter int DATA_W      = 12,
  parameter int WIN_N       = 12,
  parameter int OUT_W       = 12,
  parameter int FR          = 14,
  parameter int REPRIME_WIN = 4
)(
  input logic                       clk,
  input logic                       rst_n,
  // puertos del DUT
  input logic                       win_stb,
  input logic signed [DATA_W-1:0]   win_data [WIN_N],
  input logic                       win_valid,
  input logic                       flt_stb,
  input logic signed [OUT_W-1:0]    flt_data [WIN_N],
  input logic                       flt_valid,
  input logic                       flt_primed,
  input logic                       flt_clip,
  input logic                       flt_overrun,
  // internas
  input logic [2:0]                 st,
  input logic [1:0]                 mode_q,
  input logic [$clog2(WIN_N)-1:0]   idx,
  input logic                       primed,
  input logic [$clog2(REPRIME_WIN+1)-1:0] gap_cnt,
  input logic                       valid_q,
  input logic                       prime_q,
  input logic                       corrupt,
  input logic signed [DATA_W+3+FR-1:0] z1,
  input logic signed [DATA_W+3+FR-1:0] z2,
  input logic signed [DATA_W+3+FR-1:0] y
);

  localparam int ZW    = DATA_W + 3 + FR;
  localparam int LAT   = 5 * WIN_N + 2;
  localparam int S_IDLE = 0, S_P = 1, S_Y = 2, S_M1 = 3, S_M2 = 4, S_U = 5, S_DONE = 6;
  localparam int M_SKIP = 0, M_BRIDGE = 1, M_REAL = 2;

  int unsigned errors = 0;
  function automatic void fail(input string name);
    errors++;
    if (errors <= 20) $display("[SVA] %s violada t=%0t", name, $time);
  endfunction

  `define ASSERT_P(name, prop) \
    name: assert property (@(posedge clk) disable iff (!rst_n) prop) else fail(`"name`");

  // $stable sobre arrays desempaquetados no lo soporta todo simulador: se aplanan a vectores
  logic [WIN_N*OUT_W-1:0]  fd_flat;
  logic [WIN_N*DATA_W-1:0] wd_flat;
  always_comb begin
    for (int i = 0; i < WIN_N; i++) begin
      fd_flat[i*OUT_W  +: OUT_W]  = flt_data[i];
      wd_flat[i*DATA_W +: DATA_W] = win_data[i];
    end
  end

  wire busy   = (st != 3'(S_IDLE));
  wire accept = win_stb && !busy;

  // Registro de desplazamiento de "ventana aceptada": una sola asercion fija la latencia
  // exacta, que no haya flt_stb espurios y que cada ventana aceptada produzca uno.
  logic [LAT-1:0] acc_sh;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) acc_sh <= '0; else acc_sh <= {acc_sh[LAT-2:0], accept};

  // ---------------------------------------------------------------- protocolo
  `ASSERT_P(a_stb_latency,   flt_stb == acc_sh[LAT-1])
  `ASSERT_P(a_stb_idle,      flt_stb |-> !busy)             // libre en el mismo ciclo del stb
  `ASSERT_P(a_overrun,       flt_overrun == $past(win_stb && busy))
  `ASSERT_P(a_primed_valid,  flt_primed |-> flt_valid)
  `ASSERT_P(a_clip_valid,    flt_clip   |-> flt_valid)
  `ASSERT_P(a_valid_result,  (st == 3'(S_DONE)) |=> flt_valid == ($past(valid_q) && !$past(corrupt)))
  `ASSERT_P(a_primed_result, (st == 3'(S_DONE)) |=> flt_primed == ($past(valid_q) && !$past(corrupt) && $past(prime_q)))
  // salidas estables en reposo (entre flt_stb y la siguiente ventana aceptada)
  `ASSERT_P(a_hold_idle,     ($past(st) == 3'(S_IDLE) && !$past(win_stb))
                               |-> $stable(fd_flat) && $stable(flt_valid) && $stable(flt_primed) && $stable(flt_clip))
  // contrato de entrada: win_data estable mientras esta ocupado (salvo el ciclo del propio win_stb de overrun)
  `ASSERT_P(a_in_stable,     (busy && !win_stb) |-> $stable(wd_flat))

  // ---------------------------------------------------------------- FSM / secuenciador
  `ASSERT_P(a_fsm_legal,     st <= 3'(S_DONE))
  `ASSERT_P(a_idle_hold,     (st == 3'(S_IDLE) && !win_stb) |=> st == 3'(S_IDLE))
  `ASSERT_P(a_idle_go,       (st == 3'(S_IDLE) && win_stb)  |=> st == 3'(S_P) && idx == '0)
  `ASSERT_P(a_p_y,           (st == 3'(S_P))  |=> st == 3'(S_Y))
  `ASSERT_P(a_y_m1,          (st == 3'(S_Y))  |=> st == 3'(S_M1))
  `ASSERT_P(a_m1_m2,         (st == 3'(S_M1)) |=> st == 3'(S_M2))
  `ASSERT_P(a_m2_u,          (st == 3'(S_M2)) |=> st == 3'(S_U))
  `ASSERT_P(a_u_next,        (st == 3'(S_U) && idx != WIN_N-1) |=> st == 3'(S_P) && idx == $past(idx) + 1'b1)
  `ASSERT_P(a_u_done,        (st == 3'(S_U) && idx == WIN_N-1) |=> st == 3'(S_DONE))
  `ASSERT_P(a_done_idle,     (st == 3'(S_DONE)) |=> st == 3'(S_IDLE))
  `ASSERT_P(a_idx_range,     idx < WIN_N)
  `ASSERT_P(a_gap_range,     gap_cnt <= REPRIME_WIN)
  // el control no cambia mientras procesa una ventana
  `ASSERT_P(a_ctl_stable,    (busy && $past(busy)) |-> $stable(mode_q) && $stable(prime_q) && $stable(valid_q))

  // ---------------------------------------------------------------- politica de huecos / estado
  `ASSERT_P(a_accept_primed,  (accept && win_valid) |=> primed)
  `ASSERT_P(a_accept_mode,    $past(accept) |-> ((mode_q == 2'(M_REAL)) == valid_q))
  // politica completa de modo (caja blanca): en una ventana invalida hay puente si y solo si el filtro estaba
  // inicializado y llevaba < REPRIME_WIN-1 invalidas seguidas; si no, se congela.
  `ASSERT_P(a_mode_policy,   ($past(accept) && !valid_q) |-> ((mode_q == 2'(M_BRIDGE)) == ($past(primed) && ($past(gap_cnt) < REPRIME_WIN - 1))))
  `ASSERT_P(a_skip_frozen,   (st == 3'(S_U) && mode_q == 2'(M_SKIP)) |=> $stable(z1) && $stable(z2))
  `ASSERT_P(a_notreal_data,  (st == 3'(S_U) && mode_q != 2'(M_REAL)) |=> $stable(fd_flat))
  `ASSERT_P(a_corrupt_done,  (st == 3'(S_DONE) && corrupt) |=> !flt_valid && !primed)
  // tras "prime": y de la primera muestra es 0 (el estacionario no produce salida)
  `ASSERT_P(a_prime_zero,    (st == 3'(S_M1) && prime_q && idx == '0) |-> y == '0)

  // ---------------------------------------------------------------- rango numerico (sin desbordamiento)
  // los 2 bits altos de y, z1, z2 son siempre extension de signo (cota teorica |y| < 4948 LSB < 2^13)
  `ASSERT_P(a_range_y,  (y  >>> (ZW-2)) == '0 || (y  >>> (ZW-2)) == -1)
  `ASSERT_P(a_range_z1, (z1 >>> (ZW-2)) == '0 || (z1 >>> (ZW-2)) == -1)
  `ASSERT_P(a_range_z2, (z2 >>> (ZW-2)) == '0 || (z2 >>> (ZW-2)) == -1)

  // ---------------------------------------------------------------- reset
  // El reset es ASINCRONO: puede caer justo en el flanco de reloj, y comprobar en ese mismo instante
  // seria una carrera entre el reset del DUT y esta comprobacion. Se exige que rst_n ya estuviera bajo
  // en el flanco de BAJADA anterior (media periodo de margen).
  logic rst_n_d = 1'b1;
  always @(negedge clk) rst_n_d <= rst_n;
  always @(posedge clk) if (!rst_n && !rst_n_d) begin
    if (flt_stb || flt_overrun || flt_valid || flt_primed || flt_clip || st != 3'(S_IDLE) || primed)
      fail("a_reset_vals");
    for (int i = 0; i < WIN_N; i++) if (flt_data[i] != '0) fail("a_reset_data");
  end

  // ---------------------------------------------------------------- cover property (anti-vacuidad)
  c_accept_b2b:  cover property (@(posedge clk) disable iff (!rst_n) win_stb && flt_stb);
  c_overrun:     cover property (@(posedge clk) disable iff (!rst_n) flt_overrun);
  c_prime:       cover property (@(posedge clk) disable iff (!rst_n) st == 3'(S_DONE) && prime_q && valid_q);
  c_bridge:      cover property (@(posedge clk) disable iff (!rst_n) st == 3'(S_DONE) && mode_q == 2'(M_BRIDGE));
  c_skip:        cover property (@(posedge clk) disable iff (!rst_n) st == 3'(S_DONE) && mode_q == 2'(M_SKIP));
  c_clip:        cover property (@(posedge clk) disable iff (!rst_n) flt_stb && flt_clip);
  c_corrupt:     cover property (@(posedge clk) disable iff (!rst_n) st == 3'(S_DONE) && corrupt);

  final $display("[SVA] violaciones de aserciones: %0d", errors);
endmodule
