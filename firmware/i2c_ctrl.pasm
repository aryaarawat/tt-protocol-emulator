; I2C controller (open drain), 9-bit transfers with optional START and STOP.
; Host config: out_base = in_base = SDA, out_msb = 1, in_msb = 1, out_od = 1.
; One SCL period = 5 ticks, so SCL = clk / (5 * div).
;   50 MHz clk: div 100 -> 100 kHz, div 25 -> 400 kHz, div 10 -> 1 MHz.
; Host word: [31] START first, [30:23] byte (0xFF to read),
;            [22] ACK bit to send (1 when writing; 0 = ACK, 1 = NACK when reading),
;            [21] STOP after.
; Each transfer pushes [8:1] = byte seen on SDA, [0] = ACK slot (0 = acknowledged).
.define SDA 6
.define SCL 7

cmd:    pull
        out x, 1                ; START flag
        jmp !x, byte
        drive SDA, release      ; (repeated) START: SDA high,
        drive SCL, release [2]  ;   SCL high,
        drive SDA, low [2]      ;   SDA falls while SCL is high
        drive SCL, low
byte:   set x, 8                ; 8 data bits + ACK slot
bit:    out pins, 1             ; SDA changes while SCL is low
        drive SCL, release
        in pins, 1
        drive SCL, low
        jmp x--, bit
        push
        out x, 1                ; STOP flag
        jmp !x, cmd
        drive SDA, low          ; STOP: SDA rises while SCL is high
        drive SCL, release [2]
        drive SDA, release
        jmp cmd
