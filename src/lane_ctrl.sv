// lane_ctrl.sv
// Sequencer for one lane. Decides, on each tick_en, whether the current
// instruction executes, whether the PC advances, and handles stalls,
// per-instruction delays, halts and restarts.
//
//   IDLE  - lane disabled (ena low)
//   RUN   - execute one instruction per tick
//   STALL - instruction is waiting on a resource (e.g. PULL with empty FIFO)
//   DELAY - instruction ran; waiting `dly` extra ticks before the next one
//   HALT  - stopped until `restart`
//
// Everything only moves on tick_en, except `restart`, which takes effect
// immediately and sends the PC back to line 0. Enabling a lane also starts
// it from line 0.

`default_nettype none

module lane_ctrl (
    input  logic       clk,
    input  logic       rst_n,

    input  logic       ena,          // lane enable
    input  logic       restart,      // jump back to line 0 and run
    input  logic       tick_en,      // from clk_div: one pulse per lane step

    // from lane_decode
    input  logic [4:0] dly,          // extra ticks to wait after this instruction
    input  logic       need_stall,   // instruction can't run yet
    input  logic       is_halt,      // instruction is HALT (or illegal)

    // to lane_datapath
    output logic       exec,         // the instruction takes effect this cycle
    output logic       pc_adv,       // move the PC this cycle
    output logic       pc_reset,     // send the PC back to line 0

    output logic [2:0] state         // current state, for debug / status reads
);

    typedef enum logic [2:0] {
        IDLE  = 3'd0,
        RUN   = 3'd1,
        STALL = 3'd2,
        DELAY = 3'd3,
        HALT  = 3'd4
    } state_t;

    state_t     curr, next;
    logic [4:0] dly_cnt;             // ticks left in DELAY

    // ---------- state register ----------
    always_ff @(posedge clk) begin
        if (!rst_n)
            curr <= IDLE;
        else
            curr <= next;
    end

    // ---------- next state / control outputs ----------
    always_comb begin
        next     = curr;
        exec     = 1'b0;
        pc_adv   = 1'b0;
        pc_reset = 1'b0;

        if (!ena) begin
            next = IDLE;
        end
        else if (restart) begin
            pc_reset = 1'b1;
            next     = RUN;
        end
        else begin
            case (curr)
                IDLE: begin                      // just enabled: start at line 0
                    pc_reset = 1'b1;
                    next     = RUN;
                end

                // STALL behaves like RUN, it just remembers that we're waiting
                RUN, STALL: if (tick_en) begin
                    if (is_halt) begin
                        exec = 1'b1;             // let HALT's side effects (irq) happen
                        next = HALT;
                    end
                    else if (need_stall) begin
                        next = STALL;
                    end
                    else begin
                        exec   = 1'b1;
                        pc_adv = 1'b1;
                        if (dly != 5'd0) next = DELAY;
                        else             next = RUN;
                    end
                end

                DELAY: if (tick_en && dly_cnt == 5'd0)
                    next = RUN;

                HALT: ;                          // wait for restart

                default: next = IDLE;
            endcase
        end
    end

    // ---------- delay counter ----------
    // Loaded with dly-1 when an instruction with a delay executes, so the
    // next instruction runs exactly dly ticks later than it otherwise would.
    always_ff @(posedge clk) begin
        if (!rst_n)
            dly_cnt <= 5'd0;
        else if (exec && pc_adv && dly != 5'd0)
            dly_cnt <= dly - 5'd1;
        else if (curr == DELAY && tick_en && dly_cnt != 5'd0)
            dly_cnt <= dly_cnt - 5'd1;
    end

    assign state = curr;

endmodule
