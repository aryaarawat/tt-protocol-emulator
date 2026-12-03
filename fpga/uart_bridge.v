`default_nettype none

// USB-UART to host-SPI bridge for the FPGA build.
//
// The PC sends 6-byte host frames (command, address, 4 data bytes) at
// 115200 8N1. Each frame is clocked out on the chip's host SPI port, and the
// 4 data bytes the chip returned on CIPO are sent back to the PC. Every frame
// gets a 4-byte reply (zeros for writes).
module uart_bridge #(
    parameter integer CLKS_PER_BIT = 868,  // 100 MHz / 115200
    parameter integer SPI_HALF     = 8     // SCK = clk / 16
) (
    input  wire clk,
    input  wire rst_n,
    input  wire uart_rx,
    output reg  uart_tx,
    output reg  sck,
    output reg  copi,
    output reg  cs_n,
    input  wire cipo,
    output wire busy
);

  // ---------------- UART receive ----------------
  reg [1:0]  rx_s;
  reg [15:0] rx_cnt;
  reg [3:0]  rx_bit;
  reg [7:0]  rx_sr;
  reg        rx_busy;
  reg        rx_valid;
  reg [7:0]  rx_byte;

  always @(posedge clk) begin
    rx_s     <= {rx_s[0], uart_rx};
    rx_valid <= 1'b0;
    if (!rst_n) begin
      rx_busy <= 1'b0;
      rx_s    <= 2'b11;
    end else if (!rx_busy) begin
      if (!rx_s[1]) begin
        rx_busy <= 1'b1;
        rx_cnt  <= CLKS_PER_BIT / 2;
        rx_bit  <= 4'd0;
      end
    end else if (rx_cnt != 0) begin
      rx_cnt <= rx_cnt - 1'b1;
    end else begin
      rx_cnt <= CLKS_PER_BIT - 1;
      rx_bit <= rx_bit + 1'b1;
      if (rx_bit == 4'd0) begin
        if (rx_s[1]) rx_busy <= 1'b0;              // false start
      end else if (rx_bit <= 4'd8) begin
        rx_sr <= {rx_s[1], rx_sr[7:1]};
      end else begin
        rx_busy  <= 1'b0;                          // stop bit
        rx_valid <= 1'b1;
        rx_byte  <= rx_sr;
      end
    end
  end

  // ---------------- frame assembly and SPI ----------------
  localparam S_COLLECT = 2'd0, S_SPI = 2'd1, S_REPLY = 2'd2;
  reg [1:0]  st;
  reg [2:0]  nbytes;
  reg [47:0] frame;
  reg [31:0] reply;
  reg [5:0]  sbit;
  reg [4:0]  scnt;
  reg        sphase;

  // UART transmit of the reply
  reg [15:0] tx_cnt;
  reg [3:0]  tx_bit;
  reg [9:0]  tx_sr;
  reg [2:0]  tx_n;
  reg        tx_busy;

  always @(posedge clk) begin
    if (!rst_n) begin
      st      <= S_COLLECT;
      nbytes  <= 3'd0;
      sck     <= 1'b0;
      copi    <= 1'b0;
      cs_n    <= 1'b1;
      uart_tx <= 1'b1;
      tx_busy <= 1'b0;
    end else begin
      case (st)
        S_COLLECT: if (rx_valid) begin
          frame  <= {frame[39:0], rx_byte};
          nbytes <= nbytes + 1'b1;
          if (nbytes == 3'd5) begin
            nbytes <= 3'd0;
            st     <= S_SPI;
            sbit   <= 6'd0;
            scnt   <= 5'd0;
            sphase <= 1'b0;
            cs_n   <= 1'b0;
          end
        end

        S_SPI: begin
          // one bit = SPI_HALF clocks low, SPI_HALF clocks high
          if (scnt != SPI_HALF - 1) begin
            scnt <= scnt + 1'b1;
          end else begin
            scnt <= 5'd0;
            if (!sphase) begin
              if (sbit == 6'd48) begin
                cs_n <= 1'b1;
                st   <= S_REPLY;
                tx_n <= 3'd0;
              end else begin
                copi   <= frame[47 - sbit];
                sphase <= 1'b1;
                sck    <= 1'b0;
              end
            end else if (sck == 1'b0) begin
              sck <= 1'b1;
            end else begin
              sck    <= 1'b0;
              reply  <= {reply[30:0], cipo};
              sbit   <= sbit + 1'b1;
              sphase <= 1'b0;
            end
          end
        end

        S_REPLY: begin
          if (!tx_busy) begin
            if (tx_n == 3'd4) begin
              st <= S_COLLECT;
            end else begin
              tx_sr   <= {1'b1, reply[31:24], 1'b0};
              reply   <= {reply[23:0], 8'd0};
              tx_n    <= tx_n + 1'b1;
              tx_busy <= 1'b1;
              tx_cnt  <= 16'd0;
              tx_bit  <= 4'd0;
            end
          end
        end

        default: st <= S_COLLECT;
      endcase

      if (tx_busy) begin
        uart_tx <= tx_sr[0];
        if (tx_cnt != CLKS_PER_BIT - 1) begin
          tx_cnt <= tx_cnt + 1'b1;
        end else begin
          tx_cnt <= 16'd0;
          tx_sr  <= {1'b1, tx_sr[9:1]};
          tx_bit <= tx_bit + 1'b1;
          if (tx_bit == 4'd9) tx_busy <= 1'b0;
        end
      end else begin
        uart_tx <= 1'b1;
      end
    end
  end

  assign busy = (st != S_COLLECT);

endmodule
