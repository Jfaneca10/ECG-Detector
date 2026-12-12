// main.cpp -- bucle de simulacion de Verilator + volcado de cobertura.
// (el main que genera --binary en Verilator 5.020 NO escribe coverage.dat)
#include <memory>
#include <string>
#include "verilated.h"
#include "verilated_cov.h"
#include "Vecg_validator_tb.h"

int main(int argc, char** argv) {
  const std::unique_ptr<VerilatedContext> ctx{new VerilatedContext};
  ctx->commandArgs(argc, argv);
#ifdef WAVES
  ctx->traceEverOn(true);
#endif
  const std::unique_ptr<Vecg_validator_tb> top{new Vecg_validator_tb{ctx.get()}};
  while (!ctx->gotFinish()) {
    top->eval();
    if (!top->eventsPending()) break;
    ctx->time(top->nextTimeSlot());
  }
  top->final();
#if VM_COVERAGE
  std::string arg = ctx->commandArgsPlusMatch("cov=");   // +cov=fichero.dat
  std::string name = arg.empty() ? "coverage.dat" : arg.substr(5);
  ctx->coveragep()->write(name.c_str());
#endif
  return 0;
}
