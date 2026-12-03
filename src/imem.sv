// imem.sv
// Instruction memory for one lane: DEPTH words of 24 bits.
//
//   - Read is combinational: instr = mem[raddr] in the same cycle, because the
//     lane executes one instruction per tick and decode needs it immediately.
//     The lane shares this one read port with host read-back (see lane.sv).
//   - Any raddr >= DEPTH reads back HALT, so a runaway program stops itself.
//   - Writes come from the host and are ignored while `lock` is high
//     (tied to the lane's enable so code can't change under a running lane).
//   - Storage has no reset: the host loads the program before enabling.
//
// LATCH = 1 stores each bit in a latch (sg13cmos5l_dlhq_1, ~31 um^2) instead
// of a flip-flop with a load-enable mux (~67 um^2). To keep the latch enables
// glitch-free, a write is pipelined:
//   cycle 0  host strobe: capture address and data
//   cycle 1  write pulse rises; the address decode has been stable for a cycle
//   cycle 2  write pulse falls; data is still held, so the latch closes cleanly
// Writes must therefore be at least 3 cycles apart (host writes are ~400).

`default_nettype none

module imem #(
    parameter int DEPTH = 32,
    parameter int PCW   = 7,
    parameter bit LATCH = 1
)(
    input  logic                      clk,

    // ---- host write port ----
    input  logic                      we,
    input  logic                      lock,
    input  logic [$clog2(DEPTH)-1:0]  waddr,
    input  logic [23:0]               wdata,

    // ---- read port ----
    input  logic [PCW-1:0]            raddr,
    output logic [23:0]               instr
);

    localparam int AW = $clog2(DEPTH);

    // HALT = opcode 21 (5'b10101) in bits [23:19], everything else 0
    localparam logic [23:0] HALT_WORD = {5'd21, 19'd0};

    logic [23:0] mem [DEPTH];

    if (LATCH) begin : g_latch
        logic          we_d, we_q;
        logic [AW-1:0] waddr_q;
        logic [23:0]   wdata_q;

        always_ff @(posedge clk) begin
            we_d <= we && !lock;
            we_q <= we_d;
            if (we && !lock) begin
                waddr_q <= waddr;
                wdata_q <= wdata;
            end
        end

        for (genvar w = 0; w < DEPTH; w++) begin : g_word
            logic en;
            assign en = we_q && (waddr_q == AW'(w));
`ifdef SYNTHESIS
            for (genvar b = 0; b < 24; b++) begin : g_bit
                sg13cmos5l_dlhq_1 u_lat (.D(wdata_q[b]), .GATE(en), .Q(mem[w][b]));
            end
`else
            always_latch if (en) mem[w] = wdata_q;
`endif
        end
    end else begin : g_flop
        always_ff @(posedge clk) begin
            if (we && !lock)
                mem[waddr] <= wdata;
        end
    end

    assign instr = (raddr < PCW'(DEPTH)) ? mem[raddr[AW-1:0]] : HALT_WORD;

endmodule
