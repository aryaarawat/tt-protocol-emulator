// host_if.sv
// SPI peripheral (mode 0, MSB first) that gives the host register access.
// Everything is oversampled on clk, so SCK must be at most clk/8.
//
// Every transaction is 6 bytes with CS_N held low:
//   byte 0  command: 0x80 = write, 0x00 = read
//   byte 1  register address
//   bytes 2-5  32-bit data, most significant byte first
//              (write: host -> chip on COPI; read: chip -> host on CIPO)
//
// wr_stb pulses once after the last data bit of a write.
// rd_stb pulses once after the address byte of a read; rd_data must be valid
// in that same cycle (it is captured into the output shift register).

`default_nettype none

module host_if (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        sck,
    input  logic        copi,
    input  logic        cs_n,
    output logic        cipo,

    output logic [7:0]  addr,
    output logic        wr_stb,
    output logic [31:0] wr_data,
    output logic        rd_stb,
    input  logic [31:0] rd_data
);

    logic [2:0] sck_s;
    logic [1:0] cs_s;
    logic [1:0] copi_s;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            sck_s  <= 3'b000;
            cs_s   <= 2'b11;
            copi_s <= 2'b00;
        end else begin
            sck_s  <= {sck_s[1:0], sck};
            cs_s   <= {cs_s[0], cs_n};
            copi_s <= {copi_s[0], copi};
        end
    end

    logic sck_rise, sck_fall, active;
    assign sck_rise = sck_s[1] & ~sck_s[2];
    assign sck_fall = ~sck_s[1] & sck_s[2];
    assign active   = ~cs_s[1];

    logic [5:0]  bitcnt;
    logic [7:0]  cmd;
    logic [31:0] sr_in;
    logic [31:0] sr_out;

    always_ff @(posedge clk) begin
        if (!rst_n || !active) begin
            bitcnt  <= 6'd0;
            cmd     <= 8'd0;
            addr    <= 8'd0;
            sr_in   <= 32'd0;
            sr_out  <= 32'd0;
            cipo    <= 1'b0;
            wr_stb  <= 1'b0;
            rd_stb  <= 1'b0;
            wr_data <= 32'd0;
        end else begin
            wr_stb <= 1'b0;
            rd_stb <= 1'b0;

            if (sck_rise && bitcnt != 6'd48) begin
                sr_in  <= {sr_in[30:0], copi_s[1]};
                bitcnt <= bitcnt + 6'd1;
                if (bitcnt == 6'd7)  cmd  <= {sr_in[6:0], copi_s[1]};
                if (bitcnt == 6'd15) begin
                    addr   <= {sr_in[6:0], copi_s[1]};
                    rd_stb <= ~cmd[7];
                end
                if (bitcnt == 6'd47 && cmd[7]) begin
                    wr_data <= {sr_in[30:0], copi_s[1]};
                    wr_stb  <= 1'b1;
                end
            end

            if (rd_stb)
                sr_out <= rd_data;

            if (sck_fall && bitcnt >= 6'd16) begin
                cipo   <= sr_out[31];
                sr_out <= {sr_out[30:0], 1'b0};
            end
        end
    end

endmodule
