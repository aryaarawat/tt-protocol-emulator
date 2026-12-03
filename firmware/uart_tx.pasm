; UART transmitter, 8N1, LSB first.
; Host config: out_base = TX, out_msb = 0. One bit = 2 ticks, so baud = clk / (2 * div).
; Host pushes one byte per FIFO word in bits [7:0].
.define TX 0

        drive TX, high          ; idle high
next:   pull                    ; wait for a byte
        drive TX, low           ; start bit
        set x, 7
bit:    out pins, 1             ; data bit
        jmp x--, bit
        drive TX, high          ; stop bit
        jmp next
