module fifo #(
    parameter int WIDTH = 32,   // bits per item
    parameter int DEPTH = 4     // number of slots (power of 2)
)(
    input  logic             clk,
    input  logic             rst_n,

    // write side (host)
    input  logic             push,
    input  logic [WIDTH-1:0] wr_data,

    // read side (lane)
    input  logic             pop,
    output logic [WIDTH-1:0] rd_data,   // always the front item

    // status
    output logic             empty,
    output logic             full,
    output logic [$clog2(DEPTH):0] count
);

    localparam int PTR_W = $clog2(DEPTH);   // 4 slots -> 2-bit pointers

    logic [WIDTH-1:0] mem [0:DEPTH-1];      // the slots
    logic [PTR_W-1:0] wr_ptr;               // where the next push goes
    logic [PTR_W-1:0] rd_ptr;               // where the oldest item is

    // ---------- which requests actually happen ----------
    logic do_push, do_pop;
    assign do_pop  = pop  && !empty;              // can't pop nothing
    assign do_push = push && (!full || do_pop);   // full is OK if a slot frees up this cycle

    // ---------- the slots ----------
    always_ff @(posedge clk) begin
        if (do_push)
            mem[wr_ptr] <= wr_data;
    end

    // ---------- pointers and count ----------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wr_ptr <= '0;
            rd_ptr <= '0;
            count  <= '0;
        end else begin
            if (do_push) wr_ptr <= wr_ptr + 1'b1;   // wraps 3 -> 0 by itself
            if (do_pop)  rd_ptr <= rd_ptr + 1'b1;

            case ({do_push, do_pop})
                2'b10:   count <= count + 1'b1;     // push only
                2'b01:   count <= count - 1'b1;     // pop only
                default: ;                          // both or neither: no change
            endcase
        end
    end

    // ---------- outputs ----------
    assign rd_data = mem[rd_ptr];       // front item, always visible
    assign empty   = (count == 0);
    assign full = (count == ($clog2(DEPTH)+1)'(DEPTH));
    
endmodule
