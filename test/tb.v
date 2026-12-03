`default_nettype none
`timescale 1ns / 1ps

/* Testbench wrapper. The uio pins are modelled as pads with pull-ups:
   a pad is low if the chip drives it low or an external device pulls it low
   (ext_low), otherwise high. That covers push-pull outputs from the chip,
   inputs driven by test models, and open-drain I2C.
*/
module tb ();

  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  reg [7:0] ext_low;
  wire [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;

  wire [7:0] pad = (uio_oe & uio_out | ~uio_oe) & ~ext_low;
  assign uio_in = pad;

  // Single-bit views of the pads, so test models can wait on their edges
  wire p0 = pad[0];
  wire p1 = pad[1];
  wire p2 = pad[2];
  wire p3 = pad[3];
  wire p4 = pad[4];
  wire p5 = pad[5];
  wire p6 = pad[6];
  wire p7 = pad[7];

  tt_um_example user_project (
      .ui_in  (ui_in),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (ena),
      .clk    (clk),
      .rst_n  (rst_n)
  );

endmodule
