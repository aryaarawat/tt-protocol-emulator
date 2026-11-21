module lane_datapath #(
    parameter int NPINS     = 8,   // pins this lane controls
    parameter int OUT_BASE  = 0,   // first pin of the OUT group
    parameter int OUT_COUNT = 1    // pins in the OUT group (v0: 1)
)(
    input  logic             clk,
    input  logic             rst_n,

    // ---- from lane_ctrl ----
    input  logic             exec,        // the instruction happens this tick
    input  logic             pc_adv,      // move PC this tick
    input  logic             pc_reset,    // go back to line 0

    // ---- from lane_decode ----
    input  logic             pc_jump,
    input  logic [6:0]       pc_target,
    input  logic             x_load,
    input  logic [7:0]       x_val,
    input  logic             x_dec,
    input  logic             osr_load,
    input  logic             fifo_pop,
    input  logic             out_en,
    input  logic [5:0]       out_n,
    input  logic             drive_en,
    input  logic [4:0]       drive_pin,
    input  logic [1:0]       drive_act,
    input  logic             drive_mask,

    // ---- from the TX FIFO ----
    input  logic [31:0]      fifo_data,   // the word at the front of the mailbox

    // ---- outputs ----
    output logic [6:0]       pc,          // to imem: which line to read
    output logic             x_zero,      // to decode: is X 0?
    output logic             fifo_pop_o,  // to the FIFO: remove the front word
    output logic [NPINS-1:0] pins_out,    // what each pin is set to
    output logic [NPINS-1:0] pins_oe      // 1 = driving the pin, 0 = released
);

    localparam logic [1:0] ACT_LOW     = 2'd0;
    localparam logic [1:0] ACT_HIGH    = 2'd1;
    localparam logic [1:0] ACT_RELEASE = 2'd2;
    localparam logic [1:0] ACT_TOGGLE  = 2'd3;

    logic [15:0] x;
    logic [31:0] osr;
    integer i;

    // ==========================================================
    // Block 1: PC — which line we're on
    // ==========================================================
    always_ff @(posedge clk) begin
        if (!rst_n)
            pc <= 7'd0;
        else if (pc_reset)
            pc <= 7'd0;                    // restart: works without exec
        else if (exec && pc_adv && pc_jump)
            pc <= pc_target;               // jump
        else if (exec && pc_adv)
            pc <= pc + 7'd1;               // next line
    end

    // ==========================================================
    // Block 2: X — the counter
    // ==========================================================
    always_ff @(posedge clk) begin
        if (!rst_n)
            x <= 16'd0;
        else if (exec && x_load)
            x <= {8'd0, x_val};            // pad 8-bit value to 16 bits
        else if (exec && x_dec)
            x <= x - 16'd1;
    end

    // ==========================================================
    // Block 3: OSR — the byte being sent
    // ==========================================================
    always_ff @(posedge clk) begin
        if (!rst_n)
            osr <= 32'd0;
        else if (exec && osr_load)
            osr <= fifo_data;              
        else if (exec && out_en)
            osr <= osr >> out_n;           
    end


    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pins_out <= '1;                
            pins_oe  <= '1;                
        end

        else if (exec && out_en) begin
            for (i = 0; i < OUT_COUNT; i = i + 1) begin
                if (i < out_n) begin
                    pins_out[OUT_BASE + i] <= osr[i];
                    pins_oe [OUT_BASE + i] <= 1'b1;
                end
            end
        end

        else if (exec && drive_en) begin
            for (i = 0; i < NPINS; i = i + 1) begin
                if (drive_mask ? (i >= OUT_BASE && i < OUT_BASE + OUT_COUNT)
                               : (drive_pin == i)) begin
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

endmodule