// lane_datapath.sv
// Registers of one lane: PC, X counter, OSR (output shift register),
// ISR (input shift register) and the lane's pin drivers.
//
// Runtime configuration (host-written, see project.v):
//   out_base  pin that OUT PINS drives
//   in_base   first pin that IN PINS samples, and the pin JMP PIN tests
//   out_msb   1 = OUT shifts OSR left (MSB first), 0 = right (LSB first)
//   in_msb    1 = IN shifts ISR left (new bits at bit 0), 0 = right (new bits at bit 31)
//   out_od    1 = OUT PINS is open-drain (1 releases the pin, 0 pulls it low)

`default_nettype none

module lane_datapath #(
    parameter int NPINS = 8
)(
    input  logic             clk,
    input  logic             rst_n,

    // ---- configuration ----
    input  logic [2:0]       out_base,
    input  logic [2:0]       in_base,
    input  logic             out_msb,
    input  logic             in_msb,
    input  logic             out_od,

    // ---- from lane_ctrl ----
    input  logic             exec,
    input  logic             pc_adv,
    input  logic             pc_reset,

    // ---- from lane_decode ----
    input  logic             pc_jump,
    input  logic [6:0]       pc_target,
    input  logic             x_load,
    input  logic [7:0]       x_val,
    input  logic             x_dec,
    input  logic             osr_load,
    input  logic             fifo_pop,
    input  logic             out_en,
    input  logic             out_to_x,
    input  logic [5:0]       out_n,
    input  logic             in_en,
    input  logic             push,
    input  logic             drive_en,
    input  logic [4:0]       drive_pin,
    input  logic [1:0]       drive_act,
    input  logic             drive_mask,

    // ---- FIFOs ----
    input  logic [31:0]      fifo_data,   // front of the TX FIFO
    output logic             fifo_pop_o,
    output logic             rx_push_o,
    output logic [31:0]      rx_data,

    // ---- pins ----
    input  logic [NPINS-1:0] pins_in,     // synchronized pad values
    output logic             in_pin,      // pins_in[in_base]
    output logic [NPINS-1:0] pins_out,
    output logic [NPINS-1:0] pins_oe,

    // ---- status ----
    output logic [6:0]       pc,
    output logic             x_zero
);

    localparam logic [1:0] ACT_LOW     = 2'd0;
    localparam logic [1:0] ACT_HIGH    = 2'd1;
    localparam logic [1:0] ACT_RELEASE = 2'd2;
    localparam logic [1:0] ACT_TOGGLE  = 2'd3;

    logic [15:0] x;
    logic [31:0] osr;
    logic [31:0] isr;

    // ---------- shared shift helpers ----------
    // mask of the low n bits (n = 1..32)
    logic [31:0] nmask;
    assign nmask = (out_n == 6'd32) ? 32'hFFFF_FFFF : ((32'd1 << out_n) - 32'd1);

    // bits leaving the OSR this instruction (right-aligned)
    logic [31:0] out_bits;
    assign out_bits = out_msb ? (osr >> (6'd32 - out_n)) : (osr & nmask);

    // pins rotated so that in_base is bit 0
    logic [15:0] pins_dbl;
    logic [7:0]  pins_rot;
    assign pins_dbl = {pins_in, pins_in} >> in_base;
    assign pins_rot = pins_dbl[7:0];
    assign in_pin   = pins_in[in_base];

    logic [63:0] in_cat;
    assign in_cat = {24'd0, pins_rot, isr} >> out_n;   // right-shift mode

    // ---------- PC ----------
    always_ff @(posedge clk) begin
        if (!rst_n)
            pc <= 7'd0;
        else if (pc_reset)
            pc <= 7'd0;
        else if (exec && pc_adv && pc_jump)
            pc <= pc_target;
        else if (exec && pc_adv)
            pc <= pc + 7'd1;
    end

    // ---------- X ----------
    always_ff @(posedge clk) begin
        if (!rst_n || pc_reset)
            x <= 16'd0;
        else if (exec && x_load)
            x <= {8'd0, x_val};
        else if (exec && x_dec)
            x <= x - 16'd1;
        else if (exec && out_en && out_to_x)
            x <= out_bits[15:0];
    end

    // ---------- OSR ----------
    always_ff @(posedge clk) begin
        if (!rst_n || pc_reset)
            osr <= 32'd0;
        else if (exec && osr_load)
            osr <= fifo_data;
        else if (exec && out_en)
            osr <= out_msb ? (osr << out_n) : (osr >> out_n);
    end

    // ---------- ISR ----------
    always_ff @(posedge clk) begin
        if (!rst_n || pc_reset)
            isr <= 32'd0;
        else if (exec && push)
            isr <= 32'd0;
        else if (exec && in_en)
            isr <= in_msb ? ((isr << out_n) | ({24'd0, pins_rot} & nmask))
                          : in_cat[31:0];
    end

    // ---------- pins ----------
    // Pins start released (high-Z) so nothing is driven until a program says so.
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pins_out <= '0;
            pins_oe  <= '0;
        end
        else if (exec && out_en && !out_to_x) begin
            if (out_od) begin
                pins_out[out_base] <= 1'b0;
                pins_oe [out_base] <= ~out_bits[0];
            end else begin
                pins_out[out_base] <= out_bits[0];
                pins_oe [out_base] <= 1'b1;
            end
        end
        else if (exec && drive_en) begin
            for (int i = 0; i < NPINS; i++) begin
                if (drive_mask ? (i == int'(out_base)) : (drive_pin == 5'(i))) begin
                    case (drive_act)
                        ACT_LOW:     begin pins_out[i] <= 1'b0;         pins_oe[i] <= 1'b1; end
                        ACT_HIGH:    begin pins_out[i] <= 1'b1;         pins_oe[i] <= 1'b1; end
                        ACT_RELEASE: begin                              pins_oe[i] <= 1'b0; end
                        ACT_TOGGLE:  begin pins_out[i] <= ~pins_out[i]; pins_oe[i] <= 1'b1; end
                    endcase
                end
            end
        end
    end

    assign x_zero     = (x == 16'd0);
    assign fifo_pop_o = exec && fifo_pop;
    assign rx_push_o  = exec && push;
    assign rx_data    = isr;

endmodule
