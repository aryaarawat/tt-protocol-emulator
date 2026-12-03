// lane.sv
// One programmable protocol lane: instruction memory, sequencer, decoder,
// datapath, clock divider and TX/RX FIFOs.

`default_nettype none

module lane #(
    parameter int  DEPTH    = 32,   // instruction words
    parameter int  FIFO_D   = 4,    // TX and RX FIFO depth
    parameter bit  LATCH    = 1     // latch-based instruction memory
)(
    input  logic        clk,
    input  logic        rst_n,

    // ---- control ----
    input  logic        ena,
    input  logic        restart,
    input  logic [15:0] div,
    input  logic [2:0]  out_base,
    input  logic [2:0]  in_base,
    input  logic        out_msb,
    input  logic        in_msb,
    input  logic        out_od,

    // ---- host: program load / read-back ----
    input  logic                     im_we,
    input  logic [$clog2(DEPTH)-1:0] im_addr,
    input  logic [23:0]              im_wdata,
    output logic [23:0]              im_rdata,   // valid while the lane is disabled

    // ---- host: FIFOs ----
    input  logic        tx_push,
    input  logic [31:0] tx_data,
    input  logic        rx_pop,
    output logic [31:0] rx_data,
    output logic [2:0]  tx_count,
    output logic [2:0]  rx_count,

    // ---- pins ----
    input  logic [7:0]  pins_in,
    output logic [7:0]  pins_out,
    output logic [7:0]  pins_oe,

    // ---- status ----
    output logic [2:0]  state,
    output logic [6:0]  pc,
    output logic        irq_set
);

    logic        tick;
    logic [23:0] instr;
    logic [31:0] tx_front, isr;
    logic        tx_empty, tx_full, rx_empty, rx_full;
    logic        x_zero, in_pin, tx_pop, rx_push;

    logic [4:0]  dly;
    logic        need_stall, is_halt, halt_irq;
    logic        pc_jump, x_load, x_dec, osr_load, fifo_pop;
    logic        out_en, out_to_x, in_en, push, drive_en, drive_mask;
    logic [6:0]  pc_target;
    logic [7:0]  x_val;
    logic [5:0]  out_n;
    logic [4:0]  drive_pin;
    logic [1:0]  drive_act;
    logic        exec, pc_adv, pc_reset;

    clk_div #(.W(16)) u_div (
        .clk, .rst_n, .run(ena), .div, .tick_en(tick)
    );

    // One read port, shared: the lane reads at pc while it runs; the host
    // reads its program back at im_addr while the lane is disabled.
    logic [6:0] im_raddr;
    assign im_raddr = ena ? pc : 7'(im_addr);
    assign im_rdata = instr;

    imem #(.DEPTH(DEPTH), .PCW(7), .LATCH(LATCH)) u_imem (
        .clk, .we(im_we), .lock(ena), .waddr(im_addr), .wdata(im_wdata),
        .raddr(im_raddr), .instr
    );

    fifo #(.WIDTH(32), .DEPTH(FIFO_D)) u_txf (
        .clk, .rst_n, .push(tx_push), .wr_data(tx_data),
        .pop(tx_pop), .rd_data(tx_front),
        .empty(tx_empty), .full(tx_full), .count(tx_count)
    );

    fifo #(.WIDTH(32), .DEPTH(FIFO_D)) u_rxf (
        .clk, .rst_n, .push(rx_push), .wr_data(isr),
        .pop(rx_pop), .rd_data(rx_data),
        .empty(rx_empty), .full(rx_full), .count(rx_count)
    );

    lane_decode u_dec (
        .instr, .tx_empty, .rx_full, .x_zero, .in_pin, .pins_in,
        .dly, .need_stall, .is_halt, .halt_irq,
        .pc_jump, .pc_target, .x_load, .x_val, .x_dec, .osr_load, .fifo_pop,
        .out_en, .out_to_x, .out_n, .in_en, .push,
        .drive_en, .drive_pin, .drive_act, .drive_mask
    );

    lane_ctrl u_ctrl (
        .clk, .rst_n, .ena, .restart, .tick_en(tick),
        .dly, .need_stall, .is_halt,
        .exec, .pc_adv, .pc_reset, .state
    );

    lane_datapath #(.NPINS(8)) u_dp (
        .clk, .rst_n,
        .out_base, .in_base, .out_msb, .in_msb, .out_od,
        .exec, .pc_adv, .pc_reset,
        .pc_jump, .pc_target, .x_load, .x_val, .x_dec, .osr_load, .fifo_pop,
        .out_en, .out_to_x, .out_n, .in_en, .push,
        .drive_en, .drive_pin, .drive_act, .drive_mask,
        .fifo_data(tx_front), .fifo_pop_o(tx_pop), .rx_push_o(rx_push), .rx_data(isr),
        .pins_in, .in_pin, .pins_out, .pins_oe,
        .pc, .x_zero
    );

    assign irq_set = exec && halt_irq;

    wire _unused = &{1'b0, tx_full, rx_empty};

endmodule
