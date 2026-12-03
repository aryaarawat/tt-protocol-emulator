// clk_div.sv
// Produces tick_en: a pulse one clk cycle wide, once every `div` clk cycles.
// This is a clock ENABLE, not a new clock. Everything stays on `clk`.
//
//   div = 0 or 1 -> tick every cycle
//   div = N      -> tick every N cycles
//
// The counter restarts whenever `run` is low, so the first tick after
// enable always arrives exactly `div` cycles later.

module clk_div #(
    parameter int W = 16                 // width of the divider value
)(
    input  logic         clk,
    input  logic         rst_n,

    input  logic         run,            // lane enable; low holds the counter at 0
    input  logic [W-1:0] div,            // host-written divide value

    output logic         tick_en         // 1-cycle pulse every `div` cycles
);

    logic [W-1:0] cnt;
    logic [W-1:0] last;                  // the count value that triggers a tick

    // div-1, but treat 0 the same as 1 (tick every cycle)
    assign last = (div == '0) ? '0 : div - 1'b1;

    always_ff @(posedge clk) begin
        if (!rst_n || !run) begin
            cnt     <= '0;
            tick_en <= 1'b0;
        end
        else if (cnt >= last) begin      // >= so lowering div mid-count can't strand us
            cnt     <= '0;
            tick_en <= 1'b1;
        end
        else begin
            cnt     <= cnt + 1'b1;
            tick_en <= 1'b0;
        end
    end

endmodule
