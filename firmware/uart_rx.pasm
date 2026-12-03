; UART receiver, 8N1, LSB first, 8x oversampled.
; Host config: in_base = RX, in_msb = 0. One bit = 8 ticks, so baud = clk / (8 * div).
; Each received byte is pushed with the data in bits [31:24].
.define RX 1

start:  wait RX, low            ; falling edge of the start bit
        set x, 7 [10]           ; go to the middle of data bit 0 (1.5 bits)
bit:    in pins, 1 [6]          ; sample, then wait out the rest of the bit
        jmp x--, bit
        push                    ; middle of the stop bit
        jmp start
