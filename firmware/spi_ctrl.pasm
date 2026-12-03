; SPI controller, mode 0 (CPOL=0, CPHA=0), MSB first, full duplex.
; Host config: out_base = MOSI, in_base = MISO, out_msb = 1, in_msb = 1.
; One bit = 6 ticks, so SCLK = clk / (6 * div).
; Host word: [31:24] byte to send, [23] 1 = keep CS low for another byte.
; Each received byte is pushed in bits [7:0].
.define SCLK 2
.define CS   5

        drive CS, high
        drive SCLK, low
next:   pull
        drive CS, low
        set x, 7
bit:    out pins, 1             ; MOSI changes while SCLK is low
        drive SCLK, high        ; peripheral samples MOSI
        in pins, 1 [1]          ; we sample MISO
        drive SCLK, low
        jmp x--, bit
        push
        out x, 1                ; keep-CS flag
        jmp x--, next           ; flag set: next byte, CS stays low
        drive CS, high
        jmp next
