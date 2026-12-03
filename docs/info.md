## How it works

A programmable protocol engine: four independent **lanes**, each a tiny
processor that bit-bangs a protocol on a shared bank of 8 bidirectional pins
(P0–P7). UART, SPI and I2C are firmware, not hardware, so the same silicon can
speak other serial protocols by loading a different program.

Each lane has:

- 32 × 24-bit instruction memory (latch-based), loaded by the host
- a 5-state sequencer (IDLE, RUN, STALL, DELAY, HALT) and a 16-bit clock divider
- a 16-bit counter X, a 32-bit output shift register (OSR), a 32-bit input shift register (ISR)
- 4-entry × 32-bit TX and RX FIFOs to the host

Every instruction takes one tick (one divided clock) plus an optional 0–31 tick
delay, so protocol timing is exact: measured jitter is 0 cycles.

### Instruction set (10 opcodes)

| Op | Meaning |
|---|---|
| `nop` | do nothing |
| `jmp [cond,] label` | always, `!x` (X==0), `x--` (X!=0, then decrement), `pin`, `!pin` |
| `wait PIN, low/high` | stall until a pin has a level |
| `in pins, n` | shift n bits from the pins into ISR |
| `push` | ISR → RX FIFO (stall if full) |
| `drive PIN/out, low/high/release/toggle` | set or release one pin |
| `out pins/x, n` | shift n bits out of OSR to the OUT pin (push-pull or open-drain) or to X |
| `pull` | TX FIFO → OSR (stall if empty) |
| `set x, v` | load X |
| `halt [irq]` | stop, optionally raising IRQ |

Firmware in `firmware/` (assembled with `firmware/pemu_asm.py`):

| Program | Instructions |
|---|---|
| UART TX 8N1 | 8 |
| UART RX 8N1 (8× oversampled) | 6 |
| SPI controller, mode 0, multi-byte CS | 15 |
| I2C controller, START/STOP/ACK, open-drain | 20 |

## How to test

The host talks to the chip over SPI mode 0 on `ui[0]` SCK, `ui[1]` COPI,
`ui[2]` CS_N, `uo[0]` CIPO (SCK ≤ clk/8). Every transaction is 6 bytes:
command (`0x80` write / `0x00` read), address, 4 data bytes MSB first.

| Address | Register |
|---|---|
| `L*0x20 + 0..31` | lane L instruction word (load/read back while the lane is disabled) |
| `0x80 + L*8 + 0` | W: push TX FIFO, R: pop RX FIFO |
| `0x80 + L*8 + 1` | clock divider |
| `0x80 + L*8 + 2` | config: [2:0] out pin, [5:3] in pin, [6] OUT MSB-first, [7] IN MSB-first, [8] open-drain |
| `0x80 + L*8 + 3` | status: [2:0] state, [6:4] TX count, [10:8] RX count, [22:16] PC, [24] IRQ |
| `0xC0` | control: [3:0] lane enable, [7:4] restart, [11:8] IRQ clear |
| `0xC1` | pin values / output enables / output values |
| `0xC2` | ID = `0x50454D31` |

To run a protocol: load the program, set the divider and config, then set the
lane's enable bit. Example rates at 50 MHz: UART 115200 baud (divider 217),
I2C 100 kHz / 400 kHz / 1 MHz (divider 100 / 25 / 10), SPI up to 8.33 MHz.

## External hardware

Any SPI controller (microcontroller, USB-SPI adapter) as the host. Devices on
P0–P7, with pull-up resistors on I2C lines.
