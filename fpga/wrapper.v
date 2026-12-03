`default_nettype none

// FPGA top for the RealDigital Urbana board (100 MHz clock).
//
// The PC drives the emulator's host port through the USB-UART bridge
// (see uart_bridge.v and pemu_host.py). Four of the eight protocol pins come
// out on PMOD A; the other four are left floating-high inside the FPGA.
//
//   BTN[0]     reset (active-high pushbutton)
//   LED[3:0]   lane 0-3 running
//   LED[4]     IRQ
//   LED[8]     bridge busy
//   PMOD A     P0 (UART TX), P1 (UART RX), P6 (I2C SDA), P7 (I2C SCL)
//              -- see urbana.xdc. Jumper P0 to P1 for a UART loopback test.
module fpga_top (
    input  wire       clk_100mhz,
    input  wire [1:0] btn,
    input  wire [9:0] sw,
    output wire [8:0] led,
    input  wire       usb_uart_rx,   // PC -> FPGA
    output wire       usb_uart_tx,   // FPGA -> PC
    inout  wire       pmod_p0,
    inout  wire       pmod_p1,
    inout  wire       pmod_p6,
    inout  wire       pmod_p7
);

  // Reset: assert immediately on button press, release synchronously.
  reg [1:0] rst_sync = 2'b00;
  always @(posedge clk_100mhz or posedge btn[0]) begin
    if (btn[0]) rst_sync <= 2'b00;
    else        rst_sync <= {rst_sync[0], 1'b1};
  end
  wire rst_n = rst_sync[1];

  wire h_sck, h_copi, h_cs_n, h_cipo, bridge_busy;

  uart_bridge bridge (
      .clk    (clk_100mhz),
      .rst_n  (rst_n),
      .uart_rx(usb_uart_rx),
      .uart_tx(usb_uart_tx),
      .sck    (h_sck),
      .copi   (h_copi),
      .cs_n   (h_cs_n),
      .cipo   (h_cipo),
      .busy   (bridge_busy)
  );

  wire [7:0] uo_out, uio_out, uio_oe;
  wire [7:0] uio_in;

  tt_um_example dut (
      .ui_in  ({5'b00000, h_cs_n, h_copi, h_sck}),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena    (1'b1),
      .clk    (clk_100mhz),
      .rst_n  (rst_n)
  );
  assign h_cipo = uo_out[0];

  // Pads: tri-state outputs, pull-ups in the constraints file
  assign pmod_p0 = uio_oe[0] ? uio_out[0] : 1'bz;
  assign pmod_p1 = uio_oe[1] ? uio_out[1] : 1'bz;
  assign pmod_p6 = uio_oe[6] ? uio_out[6] : 1'bz;
  assign pmod_p7 = uio_oe[7] ? uio_out[7] : 1'bz;
  assign uio_in  = {pmod_p7, pmod_p6, 4'b1111, pmod_p1, pmod_p0};

  assign led = {bridge_busy, 3'b000, uo_out[1], uo_out[5:2]};

  wire _unused = &{1'b0, btn[1], sw, uo_out[7:6]};

endmodule
