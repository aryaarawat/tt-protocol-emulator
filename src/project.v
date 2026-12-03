`default_nettype none

// Programmable protocol emulator: 4 independent lanes that each run a small
// program to bit-bang a protocol (UART, SPI, I2C, ...) on a shared bank of 8
// bidirectional pins. A host loads programs and moves data over a SPI port.
//
// Pinout:
//   ui_in[0]    host SCK
//   ui_in[1]    host COPI
//   ui_in[2]    host CS_N
//   ui_in[7:3]  unused
//   uo_out[0]   host CIPO
//   uo_out[1]   IRQ (a lane executed HALT with the irq bit)
//   uo_out[5:2] lane 0-3 running (enabled and not halted)
//   uo_out[7:6] 0
//   uio[7:0]    protocol pins P0-P7, direction set by the lanes
//
// Register map (8-bit address):
//   lane L (L = 0..3) at base L*0x20:
//     +0x00..0x1F  instruction memory word (W: load, R: read back). Only while
//                  the lane is disabled: writes to a running lane are ignored.
//   lane L control at 0x80 + L*0x08:
//     +0  TX FIFO push (W) / RX FIFO pop (R)
//     +1  clock divider, 16 bits (R/W)
//     +2  config (R/W): [2:0] out_base [5:3] in_base [6] out_msb [7] in_msb [8] out_od
//     +3  status (R): [2:0] state [6:4] tx count [10:8] rx count [22:16] pc [24] irq
//   0xC0  CTRL: W [3:0] enable mask, [7:4] restart pulse, [11:8] irq clear
//               R [3:0] enable mask, [11:8] irq flags
//   0xC1  PINS (R): [7:0] pin values, [15:8] output enables, [23:16] output values
//   0xC2  ID   (R): 0x50454D31 ("PEM1")

module tt_um_example (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);

  localparam integer NL    = 4;
  localparam integer DEPTH = 32;

  // ---------------------------------------------------------------------------
  // Host port
  // ---------------------------------------------------------------------------
  wire [7:0]  h_addr;
  wire        h_wr, h_rd;
  wire [31:0] h_wdata;
  reg  [31:0] h_rdata;
  wire        h_cipo;

  host_if u_host (
      .clk    (clk),
      .rst_n  (rst_n),
      .sck    (ui_in[0]),
      .copi   (ui_in[1]),
      .cs_n   (ui_in[2]),
      .cipo   (h_cipo),
      .addr   (h_addr),
      .wr_stb (h_wr),
      .wr_data(h_wdata),
      .rd_stb (h_rd),
      .rd_data(h_rdata)
  );

  // ---------------------------------------------------------------------------
  // Pin synchronizer (shared by all lanes)
  // ---------------------------------------------------------------------------
  reg [7:0] pin_s1, pin_s2;
  always @(posedge clk) begin
    if (!rst_n) begin
      pin_s1 <= 8'hFF;
      pin_s2 <= 8'hFF;
    end else begin
      pin_s1 <= uio_in;
      pin_s2 <= pin_s1;
    end
  end

  // ---------------------------------------------------------------------------
  // Global control registers
  // ---------------------------------------------------------------------------
  reg  [NL-1:0] lane_en;
  reg  [NL-1:0] irq_flag;
  wire [NL-1:0] irq_set;
  wire          ctrl_wr = h_wr && (h_addr == 8'hC0);
  wire [NL-1:0] restart = ctrl_wr ? h_wdata[7:4] : {NL{1'b0}};

  always @(posedge clk) begin
    if (!rst_n) begin
      lane_en  <= {NL{1'b0}};
      irq_flag <= {NL{1'b0}};
    end else begin
      if (ctrl_wr) lane_en <= h_wdata[3:0];
      irq_flag <= (irq_flag & ~(ctrl_wr ? h_wdata[11:8] : {NL{1'b0}})) | irq_set;
    end
  end

  // ---------------------------------------------------------------------------
  // Lanes
  // ---------------------------------------------------------------------------
  wire [7:0]  pins_out [0:NL-1];
  wire [7:0]  pins_oe  [0:NL-1];
  wire [23:0] im_rdata [0:NL-1];
  wire [31:0] rx_data  [0:NL-1];
  wire [2:0]  tx_count [0:NL-1];
  wire [2:0]  rx_count [0:NL-1];
  wire [2:0]  state    [0:NL-1];
  wire [6:0]  pc       [0:NL-1];
  wire [15:0] div      [0:NL-1];
  wire [8:0]  cfg      [0:NL-1];

  genvar l;
  generate
    for (l = 0; l < NL; l = l + 1) begin : g_lane
      wire sel_im  = (h_addr[7] == 1'b0) && (h_addr[6:5] == l);
      wire sel_ctl = (h_addr[7:6] == 2'b10) && (h_addr[5:3] == l);

      reg [15:0] div_r;
      reg [8:0]  cfg_r;
      always @(posedge clk) begin
        if (!rst_n) begin
          div_r <= 16'd1;
          cfg_r <= 9'd0;
        end else if (h_wr && sel_ctl) begin
          if (h_addr[2:0] == 3'd1) div_r <= h_wdata[15:0];
          if (h_addr[2:0] == 3'd2) cfg_r <= h_wdata[8:0];
        end
      end
      assign div[l] = div_r;
      assign cfg[l] = cfg_r;

      lane #(.DEPTH(DEPTH)) u_lane (
          .clk     (clk),
          .rst_n   (rst_n),
          .ena     (lane_en[l]),
          .restart (restart[l]),
          .div     (div[l]),
          .out_base(cfg[l][2:0]),
          .in_base (cfg[l][5:3]),
          .out_msb (cfg[l][6]),
          .in_msb  (cfg[l][7]),
          .out_od  (cfg[l][8]),
          .im_we   (h_wr && sel_im),
          .im_addr (h_addr[4:0]),
          .im_wdata(h_wdata[23:0]),
          .im_rdata(im_rdata[l]),
          .tx_push (h_wr && sel_ctl && (h_addr[2:0] == 3'd0)),
          .tx_data (h_wdata),
          .rx_pop  (h_rd && sel_ctl && (h_addr[2:0] == 3'd0)),
          .rx_data (rx_data[l]),
          .tx_count(tx_count[l]),
          .rx_count(rx_count[l]),
          .pins_in (pin_s2),
          .pins_out(pins_out[l]),
          .pins_oe (pins_oe[l]),
          .state   (state[l]),
          .pc      (pc[l]),
          .irq_set (irq_set[l])
      );
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Pin merge: a pin is driven if any enabled lane drives it. Two lanes
  // driving the same pin is a firmware bug; the values are OR-ed.
  // ---------------------------------------------------------------------------
  reg [7:0] p_oe, p_out;
  integer i;
  always @(*) begin
    p_oe  = 8'd0;
    p_out = 8'd0;
    for (i = 0; i < NL; i = i + 1) begin
      if (lane_en[i]) begin
        p_oe  = p_oe | pins_oe[i];
        p_out = p_out | (pins_out[i] & pins_oe[i]);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Register read mux
  // ---------------------------------------------------------------------------
  wire [1:0] im_lane  = h_addr[6:5];
  wire [1:0] ctl_lane = h_addr[4:3];

  always @(*) begin
    h_rdata = 32'd0;
    if (h_addr[7] == 1'b0) begin
      h_rdata = {8'd0, im_rdata[im_lane]};
    end else if (h_addr[7:6] == 2'b10) begin
      if (h_addr[5] == 1'b0) begin
        case (h_addr[2:0])
          3'd0: h_rdata = rx_data[ctl_lane];
          3'd1: h_rdata = {16'd0, div[ctl_lane]};
          3'd2: h_rdata = {23'd0, cfg[ctl_lane]};
          3'd3: h_rdata = {7'd0, irq_flag[ctl_lane], 1'b0, pc[ctl_lane],
                           5'd0, rx_count[ctl_lane], 1'b0, tx_count[ctl_lane],
                           1'b0, state[ctl_lane]};
          default: h_rdata = 32'd0;
        endcase
      end
    end else begin
      case (h_addr)
        8'hC0: h_rdata = {20'd0, irq_flag, 4'd0, lane_en};
        8'hC1: h_rdata = {8'd0, p_out, p_oe, pin_s2};
        8'hC2: h_rdata = 32'h50454D31;
        default: h_rdata = 32'd0;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  wire [NL-1:0] running;
  generate
    for (l = 0; l < NL; l = l + 1) begin : g_run
      assign running[l] = lane_en[l] && (state[l] != 3'd4);
    end
  endgenerate

  assign uo_out  = {2'b00, running, |irq_flag, h_cipo};
  assign uio_out = p_out;
  assign uio_oe  = p_oe;

  wire _unused = &{ena, ui_in[7:3], 1'b0};

endmodule
