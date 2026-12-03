`default_nettype none

// FPGA stand-in for the one IHP standard cell the RTL instantiates directly
// (the latch used by the instruction memory, see src/imem.sv). Add this file
// to the FPGA project; the ASIC flow uses the real cell from the PDK.
module sg13cmos5l_dlhq_1 (
    output reg  Q,
    input  wire D,
    input  wire GATE
);
  always @(*) if (GATE) Q = D;
endmodule
