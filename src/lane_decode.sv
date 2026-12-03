// lane_decode.sv
// Pure combinational decode of one 24-bit lane instruction.
//
//   [23:19] opcode   [18:14] delay (extra ticks after the instruction)
//   [13:11] unused   [10:0]  argument (layout depends on opcode)
//
//   NOP   0
//   JMP   1  cond[10:7] target[6:0]
//              cond 0 always, 1 X==0, 2 X!=0 then X-- (post-decrement),
//                   3 in-pin high, 4 in-pin low
//   WAIT  2  pin[10:6] pol[5]          stall until pin == pol
//   IN    3  src[10:8]=0 (pins) n[7:3] shift n bits from pins into ISR
//   PUSH  4                            ISR -> RX FIFO (stall if full), ISR = 0
//   DRIVE 6  pin[10:6] act[5:4] mask[3] set one pin (or the OUT pin when mask)
//   OUT   7  dst[10:8] (0 pins, 1 X) n[7:3]  shift n bits out of OSR
//   PULL  9                            TX FIFO -> OSR (stall if empty)
//   SET  12  dst[10:8]=1 (X) val[7:0]
//   HALT 21  irq[10]
//   anything else halts (so a corrupted program stops instead of misbehaving)
//
// n = 0 means 32.

`default_nettype none

module lane_decode (
    input  logic [23:0] instr,
    input  logic        tx_empty,
    input  logic        rx_full,
    input  logic        x_zero,
    input  logic        in_pin,      // the lane's IN pin (pins[in_base])
    input  logic [7:0]  pins_in,     // all synchronized pins, for WAIT

    output logic [4:0]  dly,
    output logic        need_stall,
    output logic        is_halt,
    output logic        halt_irq,

    output logic        pc_jump,
    output logic [6:0]  pc_target,
    output logic        x_load,
    output logic [7:0]  x_val,
    output logic        x_dec,
    output logic        osr_load,
    output logic        fifo_pop,
    output logic        out_en,
    output logic        out_to_x,
    output logic [5:0]  out_n,
    output logic        in_en,
    output logic        push,
    output logic        drive_en,
    output logic [4:0]  drive_pin,
    output logic [1:0]  drive_act,
    output logic        drive_mask
);

    localparam logic [4:0] OP_NOP   = 5'd0;
    localparam logic [4:0] OP_JMP   = 5'd1;
    localparam logic [4:0] OP_WAIT  = 5'd2;
    localparam logic [4:0] OP_IN    = 5'd3;
    localparam logic [4:0] OP_PUSH  = 5'd4;
    localparam logic [4:0] OP_DRIVE = 5'd6;
    localparam logic [4:0] OP_OUT   = 5'd7;
    localparam logic [4:0] OP_PULL  = 5'd9;
    localparam logic [4:0] OP_SET   = 5'd12;
    localparam logic [4:0] OP_HALT  = 5'd21;

    localparam logic [3:0] COND_ALWAYS = 4'd0;
    localparam logic [3:0] COND_XZERO  = 4'd1;
    localparam logic [3:0] COND_XDEC   = 4'd2;
    localparam logic [3:0] COND_PIN    = 4'd3;
    localparam logic [3:0] COND_NPIN   = 4'd4;

    localparam logic [2:0] DST_PINS = 3'd0;
    localparam logic [2:0] DST_X    = 3'd1;

    logic [4:0]  op;
    logic [10:0] arg;
    assign op  = instr[23:19];
    assign dly = instr[18:14];
    assign arg = instr[10:0];

    logic [3:0] jmp_cond;   assign jmp_cond = arg[10:7];
    logic [2:0] dst;        assign dst      = arg[10:8];
    logic [4:0] n_field;    assign n_field  = arg[7:3];
    logic       wait_pol;   assign wait_pol = arg[5];
    logic       wait_val;   assign wait_val = (drive_pin < 5'd8) ? pins_in[drive_pin[2:0]] : 1'b0;

    assign pc_target  = arg[6:0];
    assign x_val      = arg[7:0];
    assign drive_pin  = arg[10:6];
    assign drive_act  = arg[5:4];
    assign drive_mask = arg[3];
    assign out_n      = (n_field == 5'd0) ? 6'd32 : {1'b0, n_field};
    assign halt_irq   = (op == OP_HALT) && arg[10];

    always_comb begin
        need_stall = 1'b0;
        is_halt    = 1'b0;
        pc_jump    = 1'b0;
        x_load     = 1'b0;
        x_dec      = 1'b0;
        osr_load   = 1'b0;
        fifo_pop   = 1'b0;
        out_en     = 1'b0;
        out_to_x   = 1'b0;
        in_en      = 1'b0;
        push       = 1'b0;
        drive_en   = 1'b0;

        case (op)
            OP_NOP: ;

            OP_JMP: begin
                case (jmp_cond)
                    COND_ALWAYS: pc_jump = 1'b1;
                    COND_XZERO:  pc_jump = x_zero;
                    COND_XDEC: begin
                        x_dec   = 1'b1;
                        pc_jump = !x_zero;
                    end
                    COND_PIN:    pc_jump = in_pin;
                    COND_NPIN:   pc_jump = !in_pin;
                    default:     is_halt = 1'b1;
                endcase
            end

            OP_WAIT: need_stall = (wait_val != wait_pol);

            OP_IN: begin
                if (dst == DST_PINS) in_en   = 1'b1;
                else                 is_halt = 1'b1;
            end

            OP_PUSH: begin
                if (rx_full) need_stall = 1'b1;
                else         push       = 1'b1;
            end

            OP_DRIVE: drive_en = 1'b1;

            OP_OUT: begin
                case (dst)
                    DST_PINS: out_en = 1'b1;
                    DST_X: begin
                        out_en   = 1'b1;
                        out_to_x = 1'b1;
                    end
                    default: is_halt = 1'b1;
                endcase
            end

            OP_PULL: begin
                if (tx_empty)
                    need_stall = 1'b1;
                else begin
                    osr_load = 1'b1;
                    fifo_pop = 1'b1;
                end
            end

            OP_SET: begin
                if (dst == DST_X) x_load  = 1'b1;
                else              is_halt = 1'b1;
            end

            OP_HALT: is_halt = 1'b1;

            default: is_halt = 1'b1;
        endcase
    end

endmodule
