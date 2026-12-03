# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# Tests for the programmable protocol emulator.
#
# The chip is driven only through its pins: a host SPI port on ui_in/uo_out
# loads programs and moves data, and the protocols run on the uio pad bank,
# where Python models of a UART terminal, a SPI peripheral and an I2C EEPROM
# sit. That keeps the same tests usable on the gate-level netlist.

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import (ClockCycles, FallingEdge, First, Lock, RisingEdge,
                             ValueChange)
from cocotb.utils import get_sim_time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "firmware"))
from pemu_asm import assemble, assemble_file  # noqa: E402

FW_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "firmware")
CLK_NS = 20                     # 50 MHz
SEED = int(os.environ.get("RANDOM_SEED_PEMU", "2026"))

# Pad assignment used by the tests (matches the .define lines in firmware/)
P_UART_TX, P_UART_RX = 0, 1
P_SCLK, P_MOSI, P_MISO, P_CS = 2, 3, 4, 5
P_SDA, P_SCL = 6, 7

# Register map (see src/project.v)
R_CTRL, R_PINS, R_ID = 0xC0, 0xC1, 0xC2
ST_IDLE, ST_RUN, ST_STALL, ST_DELAY, ST_HALT = range(5)

# Count of randomized transactions checked, across all tests
STATS = {"txns": 0}


def ctl(lane, reg):
    return 0x80 + 8 * lane + reg


def cfg(out_base=0, in_base=0, out_msb=0, in_msb=0, od=0):
    return out_base | (in_base << 3) | (out_msb << 6) | (in_msb << 7) | (od << 8)


def fw(name):
    return assemble_file(os.path.join(FW_DIR, name))


def now_cycles():
    return round(get_sim_time(unit="ns") / CLK_NS)


def pad(dut, n):
    return getattr(dut, f"p{n}")


# ---------------------------------------------------------------------------
# Host SPI port (mode 0, SCK = clk / 8)
# ---------------------------------------------------------------------------
class Host:
    HALF = 4

    def __init__(self, dut):
        self.dut = dut
        self._ui = 0b100
        self._lock = Lock()
        dut.ui_in.value = self._ui

    def _drive(self, sck, copi, cs_n):
        self._ui = sck | (copi << 1) | (cs_n << 2)
        self.dut.ui_in.value = self._ui

    async def _frame(self, cmd, addr, data):
        async with self._lock:
            return await self._frame_locked(cmd, addr, data)

    async def _frame_locked(self, cmd, addr, data):
        word = (cmd << 40) | (addr << 32) | (data & 0xFFFFFFFF)
        rx = 0
        self._drive(0, 0, 0)
        await ClockCycles(self.dut.clk, self.HALF)
        for i in range(48):
            bit = (word >> (47 - i)) & 1
            self._drive(0, bit, 0)
            await ClockCycles(self.dut.clk, self.HALF)
            self._drive(1, bit, 0)
            await ClockCycles(self.dut.clk, self.HALF)
            rx = (rx << 1) | (int(self.dut.uo_out.value) & 1)
        self._drive(0, 0, 0)
        await ClockCycles(self.dut.clk, self.HALF)
        self._drive(0, 0, 1)
        await ClockCycles(self.dut.clk, 2 * self.HALF)
        return rx & 0xFFFFFFFF

    async def write(self, addr, data):
        await self._frame(0x80, addr, data)

    async def read(self, addr):
        return await self._frame(0x00, addr, 0)

    async def status(self, lane):
        s = await self.read(ctl(lane, 3))
        return {"state": s & 7, "tx": (s >> 4) & 7, "rx": (s >> 8) & 7,
                "pc": (s >> 16) & 0x7F, "irq": (s >> 24) & 1}

    async def load(self, lane, words):
        for i, w in enumerate(words):
            await self.write(lane * 0x20 + i, w)

    async def setup_lane(self, lane, words, div, config):
        await self.load(lane, words)
        await self.write(ctl(lane, 1), div)
        await self.write(ctl(lane, 2), config)

    async def enable(self, mask):
        await self.write(R_CTRL, mask)

    async def push(self, lane, word):
        """Push into the TX FIFO, waiting for space first."""
        while (await self.status(lane))["tx"] >= 4:
            pass
        await self.write(ctl(lane, 0), word)

    async def pop(self, lane, timeout_frames=2000):
        """Pop one word from the RX FIFO, waiting until there is one."""
        for _ in range(timeout_frames):
            if (await self.status(lane))["rx"] > 0:
                return await self.read(ctl(lane, 0))
        raise AssertionError(f"lane {lane}: RX FIFO stayed empty")


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = 0b100
    dut.ext_low.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)
    return Host(dut)


def set_ext(dut, n, low):
    v = int(dut.ext_low.value)
    v = (v | (1 << n)) if low else (v & ~(1 << n))
    dut.ext_low.value = v


# ---------------------------------------------------------------------------
# Edge recorder, for timing measurements
# ---------------------------------------------------------------------------
class EdgeLog:
    def __init__(self, sig):
        self.sig = sig
        self.edges = []          # (cycle, new value)
        self._task = cocotb.start_soon(self._run())

    async def _run(self):
        while True:
            await ValueChange(self.sig)
            self.edges.append((now_cycles(), int(self.sig.value)))

    def stop(self):
        self._task.cancel()

    def rising(self):
        return [t for t, v in self.edges if v == 1]

    def falling(self):
        return [t for t, v in self.edges if v == 0]


def jitter(intervals, unit):
    """Largest distance of any interval from a whole multiple of `unit`."""
    return max(abs(iv - round(iv / unit) * unit) for iv in intervals)


# ---------------------------------------------------------------------------
# Device models
# ---------------------------------------------------------------------------
async def uart_recv(dut, pin, bit_cycles):
    """Receive one 8N1 frame on a pad (a UART terminal)."""
    sig = pad(dut, pin)
    await FallingEdge(sig)
    await ClockCycles(dut.clk, bit_cycles // 2)
    assert int(sig.value) == 0, "start bit not low at mid-bit"
    data = 0
    for i in range(8):
        await ClockCycles(dut.clk, bit_cycles)
        data |= int(sig.value) << i
    await ClockCycles(dut.clk, bit_cycles)
    assert int(sig.value) == 1, "stop bit not high"
    return data


async def uart_send(dut, pin, byte, bit_cycles):
    """Send one 8N1 frame into a pad (a UART terminal)."""
    bits = [0] + [(byte >> i) & 1 for i in range(8)] + [1]
    for b in bits:
        set_ext(dut, pin, b == 0)
        await ClockCycles(dut.clk, bit_cycles)
    set_ext(dut, pin, False)


class SpiPeripheralMulti:
    """SPI mode 0 peripheral that supports multi-byte transactions."""

    def __init__(self, dut, reply_fn):
        self.dut = dut
        self.reply_fn = reply_fn      # fn(txn_so_far) -> next byte to send
        self.received = []
        self._task = cocotb.start_soon(self._run())

    async def _run(self):
        sclk, mosi, cs = pad(self.dut, P_SCLK), pad(self.dut, P_MOSI), pad(self.dut, P_CS)
        while True:
            await FallingEdge(cs)
            txn, bitn, cur, out = [], 0, 0, self.reply_fn([])
            set_ext(self.dut, P_MISO, ((out >> 7) & 1) == 0)
            while True:
                await First(RisingEdge(sclk), RisingEdge(cs))
                if int(cs.value) == 1:
                    break
                cur = (cur << 1) | int(mosi.value)
                bitn += 1
                await First(FallingEdge(sclk), RisingEdge(cs))
                if int(cs.value) == 1:
                    break
                if bitn == 8:
                    txn.append(cur)
                    cur, bitn = 0, 0
                    out = self.reply_fn(txn)
                    set_ext(self.dut, P_MISO, ((out >> 7) & 1) == 0)
                else:
                    set_ext(self.dut, P_MISO, ((out >> (7 - bitn)) & 1) == 0)
            set_ext(self.dut, P_MISO, False)
            self.received.append(txn)

    def stop(self):
        self._task.cancel()


class I2CEeprom:
    """24C02-style I2C EEPROM: 256 bytes, one address byte, sequential access."""

    def __init__(self, dut, addr=0x50, size=256):
        self.dut = dut
        self.addr = addr
        self.mem = [0xFF] * size
        self.ptr = 0
        self.starts = 0
        self.stops = 0
        self._task = cocotb.start_soon(self._run())

    def _sda(self, low):
        set_ext(self.dut, P_SDA, low)

    async def _run(self):
        sda, scl = pad(self.dut, P_SDA), pad(self.dut, P_SCL)
        state = "idle"          # idle, addr, word, write, read, ignore
        bitn, shift, out = 0, 0, 0
        prev_sda, prev_scl = 1, 1
        sending = False
        while True:
            await First(ValueChange(sda), ValueChange(scl))
            s, c = int(sda.value), int(scl.value)

            if c == 1 and prev_scl == 1 and s != prev_sda:
                # START or STOP
                self._sda(False)
                sending = False
                if s == 0:
                    self.starts += 1
                    state, bitn, shift = "addr", 0, 0
                else:
                    self.stops += 1
                    state = "idle"

            elif c == 1 and prev_scl == 0:
                # SCL rising: sample
                if state in ("addr", "word", "write") and bitn < 8:
                    shift = (shift << 1) | s
                if state == "read" and bitn == 8:
                    if s == 1:          # master NACK: done sending
                        state = "ignore"
                bitn += 1

            elif c == 0 and prev_scl == 1:
                # SCL falling: change SDA
                if state in ("addr", "word", "write"):
                    if bitn == 8:
                        ack = True
                        if state == "addr" and (shift >> 1) != self.addr:
                            ack = False
                        self._sda(ack)
                        if not ack:
                            state = "ignore"
                    elif bitn == 9:
                        self._sda(False)
                        byte, bitn = shift & 0xFF, 0
                        shift = 0
                        if state == "addr":
                            if byte & 1:
                                state = "read"
                                out = self.mem[self.ptr]
                                self._sda(((out >> 7) & 1) == 0)
                                sending = True
                            else:
                                state = "word"
                        elif state == "word":
                            self.ptr = byte % len(self.mem)
                            state = "write"
                        else:
                            self.mem[self.ptr] = byte
                            self.ptr = (self.ptr + 1) % len(self.mem)
                elif state == "read":
                    if bitn < 8:
                        self._sda(((out >> (7 - bitn)) & 1) == 0)
                    elif bitn == 8:
                        self._sda(False)          # release for master ACK
                        self.ptr = (self.ptr + 1) % len(self.mem)
                    elif bitn == 9:
                        bitn = 0
                        out = self.mem[self.ptr]
                        self._sda(((out >> 7) & 1) == 0)
                elif state == "ignore":
                    self._sda(False)

            prev_sda, prev_scl = s, c

    def stop(self):
        self._task.cancel()


# ---------------------------------------------------------------------------
# Lane drivers used by the tests (host side of each protocol)
# ---------------------------------------------------------------------------
UART_TX_CFG = cfg(out_base=P_UART_TX)
UART_RX_CFG = cfg(in_base=P_UART_RX)
SPI_CFG = cfg(out_base=P_MOSI, in_base=P_MISO, out_msb=1, in_msb=1)
I2C_CFG = cfg(out_base=P_SDA, in_base=P_SDA, out_msb=1, in_msb=1, od=1)


def i2c_word(byte, start=0, stop=0, ack_bit=1):
    return (start << 31) | (byte << 23) | (ack_bit << 22) | (stop << 21)


async def i2c_xfer(host, lane, byte, start=0, stop=0, ack_bit=1):
    """One 9-bit I2C transfer. Returns (byte on the bus, acked)."""
    await host.push(lane, i2c_word(byte, start, stop, ack_bit))
    r = await host.pop(lane)
    return (r >> 1) & 0xFF, (r & 1) == 0


async def eeprom_write(host, lane, dev, mem_addr, data):
    _, ack = await i2c_xfer(host, lane, dev << 1, start=1)
    assert ack, "EEPROM did not ACK its address (write)"
    _, ack = await i2c_xfer(host, lane, mem_addr)
    assert ack
    for i, b in enumerate(data):
        _, ack = await i2c_xfer(host, lane, b, stop=int(i == len(data) - 1))
        assert ack


async def eeprom_read(host, lane, dev, mem_addr, n):
    _, ack = await i2c_xfer(host, lane, dev << 1, start=1)
    assert ack
    _, ack = await i2c_xfer(host, lane, mem_addr)
    assert ack
    _, ack = await i2c_xfer(host, lane, (dev << 1) | 1, start=1)
    assert ack, "EEPROM did not ACK its address (read)"
    out = []
    for i in range(n):
        last = i == n - 1
        b, _ = await i2c_xfer(host, lane, 0xFF, ack_bit=int(last), stop=int(last))
        out.append(b)
    return out


async def spi_xfer(host, lane, data):
    """Full-duplex SPI transaction with CS held low across all bytes."""
    rx = []
    for i, b in enumerate(data):
        keep = int(i < len(data) - 1)
        await host.push(lane, (b << 24) | (keep << 23))
        rx.append((await host.pop(lane)) & 0xFF)
    return rx


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
@cocotb.test()
async def test_host_registers(dut):
    """Host port: ID, random program load and read-back, config registers."""
    host = await reset(dut)
    rng = random.Random(SEED)

    assert await host.read(R_ID) == 0x50454D31

    for lane in range(4):
        words = [rng.randrange(1 << 24) for _ in range(32)]
        await host.load(lane, words)
        for i, w in enumerate(words):
            got = await host.read(lane * 0x20 + i)
            assert got == w, f"lane {lane} word {i}: wrote {w:06X} read {got:06X}"
            STATS["txns"] += 1
        div, c = rng.randrange(1 << 16), rng.randrange(1 << 9)
        await host.write(ctl(lane, 1), div)
        await host.write(ctl(lane, 2), c)
        assert await host.read(ctl(lane, 1)) == div
        assert await host.read(ctl(lane, 2)) == c
        STATS["txns"] += 2

    # writes to a running lane's program are ignored
    await host.load(0, [0x000000])          # NOP...
    await host.load(0, assemble("top: jmp top"))
    await host.enable(0b0001)
    await host.write(0x00, 0x123456)
    await host.enable(0)                    # read-back works while disabled
    assert await host.read(0x00) == assemble("top: jmp top")[0]
    dut._log.info(f"host register checks: {STATS['txns']}")


@cocotb.test()
async def test_isa(dut):
    """Instruction-level behaviour: delays, stalls, waits, jumps, halts, irq."""
    host = await reset(dut)
    rng = random.Random(SEED + 1)

    # --- DRIVE toggle with random delay and divider: exact period ---
    for _ in range(6):
        d, div = rng.randrange(32), rng.randrange(1, 6)
        prog = assemble(f"top: drive 0, toggle [{d}]\n jmp top")
        await host.setup_lane(0, prog, div, 0)
        log = EdgeLog(dut.p0)
        await host.enable(0b0001)
        await ClockCycles(dut.clk, (2 + d) * div * 2 * 6)
        log.stop()
        await host.enable(0)
        ts = [t for t, _ in log.edges][1:]      # first edge is the initial drive
        ivs = [b - a for a, b in zip(ts, ts[1:])]
        assert len(ivs) >= 4
        assert all(iv == (2 + d) * div for iv in ivs), f"d={d} div={div}: {ivs}"
        STATS["txns"] += 1

    # --- HALT with irq, status, irq clear, restart ---
    await host.setup_lane(1, assemble("drive 3, high\n halt irq"), 1, 0)
    await host.enable(0b0010)
    await ClockCycles(dut.clk, 20)
    st = await host.status(1)
    assert st["state"] == ST_HALT and st["irq"] == 1
    assert (int(dut.uo_out.value) >> 1) & 1 == 1, "IRQ pin not set"
    assert (int(dut.uo_out.value) >> 3) & 1 == 0, "lane 1 should not be running"
    await host.write(R_CTRL, 0b0010 | (0b0010 << 8))     # clear irq, keep enabled
    assert (await host.status(1))["irq"] == 0
    await host.write(R_CTRL, 0b0010 | (0b0010 << 4))     # restart
    await ClockCycles(dut.clk, 20)
    assert (await host.status(1))["irq"] == 1
    await host.write(R_CTRL, 0b0000 | (0b0010 << 8))

    # --- illegal opcode halts without irq ---
    await host.setup_lane(2, [31 << 19], 1, 0)
    await host.enable(0b0100)
    await ClockCycles(dut.clk, 10)
    st = await host.status(2)
    assert st["state"] == ST_HALT and st["irq"] == 0 and st["pc"] == 0
    await host.enable(0)

    # --- PULL stalls on empty FIFO, OUT X / JMP !X branch on data ---
    prog = assemble("""
        top:  pull
              out x, 1
              jmp !x, zero
              drive 4, high
              jmp top
        zero: drive 4, low
              jmp top
    """)
    await host.setup_lane(3, prog, 1, 0)
    await host.enable(0b1000)
    await ClockCycles(dut.clk, 10)
    assert (await host.status(3))["state"] == ST_STALL
    for _ in range(8):
        b = rng.randrange(2)
        await host.push(3, b)
        await ClockCycles(dut.clk, 10)
        assert int(dut.p4.value) == b
        STATS["txns"] += 1
    await host.enable(0)

    # --- WAIT on a pin, JMP pin / !pin ---
    prog = assemble("""
              drive 2, low
              wait 5, high
              drive 2, high
        loop: jmp pin, hi
              drive 3, low
              jmp loop
        hi:   drive 3, high
              jmp loop
    """)
    await host.setup_lane(0, prog, 1, cfg(in_base=6))
    set_ext(dut, 5, True)
    await host.enable(0b0001)
    await ClockCycles(dut.clk, 30)
    assert int(dut.p2.value) == 0 and (await host.status(0))["state"] == ST_STALL
    set_ext(dut, 5, False)
    await ClockCycles(dut.clk, 10)
    assert int(dut.p2.value) == 1
    for _ in range(6):
        b = rng.randrange(2)
        set_ext(dut, 6, b == 0)
        await ClockCycles(dut.clk, 10)
        assert int(dut.p3.value) == b
        STATS["txns"] += 1
    await host.enable(0)
    dut.ext_low.value = 0

    # --- PUSH stalls when the RX FIFO is full; IN with every shift width ---
    prog = assemble("top: in pins, 8\n push\n jmp top")
    await host.setup_lane(1, prog, 1, cfg(in_base=0, in_msb=1))
    dut.ext_low.value = 0x5A ^ 0xFF          # pads read 0x5A
    await host.enable(0b0010)
    await ClockCycles(dut.clk, 50)
    st = await host.status(1)
    assert st["rx"] == 4 and st["state"] == ST_STALL
    for _ in range(4):
        assert await host.pop(1) == 0x5A
    await host.enable(0)
    dut.ext_low.value = 0
    dut._log.info("ISA checks passed")


@cocotb.test()
async def test_isa_edge_cases(dut):
    """Illegal encodings halt, NOP/JMP !pin/DRIVE out/open-drain, PINS register."""
    host = await reset(dut)

    # Illegal argument encodings must halt the lane (never misbehave)
    bad = {
        "jmp cond 9":   (1 << 19) | (9 << 7),
        "in src 2":     (3 << 19) | (2 << 8),
        "out dst 5":    (7 << 19) | (5 << 8),
        "set dst 0":    (12 << 19),
        "opcode 31":    (31 << 19),
    }
    for name, word in bad.items():
        await host.setup_lane(2, [0, word], 1, 0)     # NOP, then the bad word
        await host.enable(0b0100)
        await ClockCycles(dut.clk, 10)
        st = await host.status(2)
        assert st["state"] == ST_HALT and st["pc"] == 1, f"{name}: {st}"
        await host.enable(0)
        STATS["txns"] += 1

    # JMP !pin, DRIVE out (mask), RELEASE, open-drain OUT, PINS read-back
    prog = assemble("""
        top:  jmp !pin, lo
              drive out, high
              jmp top
        lo:   drive out, release
              pull
              out pins, 1
              halt
    """)
    await host.setup_lane(0, prog, 1, cfg(out_base=4, in_base=7, od=1))
    await host.enable(0b0001)
    await ClockCycles(dut.clk, 10)
    pins = await host.read(R_PINS)
    assert (pins >> 8) & 0x10 and (pins >> 16) & 0x10, f"P4 should be driven high: {pins:06X}"
    set_ext(dut, 7, True)                     # in pin low -> release, then OUT open-drain
    await ClockCycles(dut.clk, 10)
    pins = await host.read(R_PINS)
    assert not (pins >> 8) & 0x10, "P4 should be released"
    await host.push(0, 0)                     # OUT 0 open-drain: pull low
    await ClockCycles(dut.clk, 5)
    assert int(dut.p4.value) == 0
    assert (await host.status(0))["state"] == ST_HALT
    await host.enable(0)
    dut.ext_low.value = 0

    # unmapped registers read as 0
    for a in (0xA0, 0x86, 0xC3, 0xFF):
        assert await host.read(a) == 0, f"reg {a:02X}"


@cocotb.test()
async def test_uart_tx(dut):
    """UART TX firmware: random bytes to a terminal model, exact bit timing."""
    host = await reset(dut)
    rng = random.Random(SEED + 2)
    div = 4
    bit = 2 * div
    await host.setup_lane(0, fw("uart_tx.pasm"), div, UART_TX_CFG)
    await host.enable(0b0001)

    data = [rng.randrange(256) for _ in range(32)]
    log = EdgeLog(dut.p0)

    async def feeder():
        for b in data:
            await host.push(0, b)
    cocotb.start_soon(feeder())
    for b in data:
        got = await uart_recv(dut, P_UART_TX, bit)
        assert got == b, f"sent 0x{b:02X}, terminal got 0x{got:02X}"
        STATS["txns"] += 1
    log.stop()
    ts = [t for t, _ in log.edges]
    j = jitter([b - a for a, b in zip(ts, ts[1:])], bit)
    dut._log.info(f"UART TX: {len(data)} bytes OK, edge jitter {j} cycles")
    assert j == 0


@cocotb.test()
async def test_uart_rx(dut):
    """UART RX firmware: random bytes from a terminal model, with baud error."""
    host = await reset(dut)
    rng = random.Random(SEED + 3)
    div = 8
    bit = 8 * div
    await host.setup_lane(1, fw("uart_rx.pasm"), div, UART_RX_CFG)
    await host.enable(0b0010)
    await ClockCycles(dut.clk, 20)

    for i in range(32):
        b = rng.randrange(256)
        # sender clock off by up to +-2.5%
        sbit = bit + rng.choice([-1, 0, 1]) * rng.randrange(0, 2)
        await uart_send(dut, P_UART_RX, b, sbit)
        await ClockCycles(dut.clk, rng.randrange(0, 3 * bit))
        got = (await host.pop(1)) >> 24
        assert got == b, f"terminal sent 0x{b:02X}, lane got 0x{got:02X}"
        STATS["txns"] += 1
    dut._log.info("UART RX: 32 bytes OK")


@cocotb.test()
async def test_spi(dut):
    """SPI controller firmware against a mode-0 peripheral model."""
    host = await reset(dut)
    rng = random.Random(SEED + 4)
    replies = {}

    def reply(txn):
        # peripheral answers byte i with a value derived from the transaction so far
        v = rng.randrange(256)
        replies.setdefault(len(sent_txns) - 1, []).append(v)
        return v

    sent_txns = []
    periph = SpiPeripheralMulti(dut, reply)
    await host.setup_lane(2, fw("spi_ctrl.pasm"), 1, SPI_CFG)
    await host.enable(0b0100)

    sclk = EdgeLog(dut.p2)
    for t in range(24):
        n = rng.randrange(1, 5)
        data = [rng.randrange(256) for _ in range(n)]
        sent_txns.append(data)
        rx = await spi_xfer(host, 2, data)
        await ClockCycles(dut.clk, 20)
        assert periph.received[-1] == data, f"txn {t}: peripheral got {periph.received[-1]}, sent {data}"
        assert rx == replies[t][:n], f"txn {t}: controller got {rx}, peripheral sent {replies[t][:n]}"
        STATS["txns"] += 1
    sclk.stop()
    periph.stop()

    # SCLK: 6 cycles per bit at div=1, 50% duty, no jitter inside a byte
    r = sclk.rising()
    per = [b - a for a, b in zip(r, r[1:]) if b - a < 12]
    assert per and all(p == 6 for p in per), set(per)
    hi = [f - r0 for r0, f in zip(sclk.rising(), sclk.falling())]
    assert all(h == 3 for h in hi), set(hi)
    dut._log.info(f"SPI: 24 transactions OK, SCLK period 6 cycles = {50/6:.2f} MHz")


@cocotb.test()
async def test_i2c_eeprom(dut):
    """I2C controller firmware: write and read back a 24C02-style EEPROM."""
    host = await reset(dut)
    rng = random.Random(SEED + 5)
    eep = I2CEeprom(dut, addr=0x50)
    await host.setup_lane(3, fw("i2c_ctrl.pasm"), 4, I2C_CFG)
    await host.enable(0b1000)

    shadow, blocks = {}, []
    for _ in range(10):
        a = rng.randrange(0, 240)
        data = [rng.randrange(256) for _ in range(rng.randrange(1, 5))]
        await eeprom_write(host, 3, 0x50, a, data)
        for i, b in enumerate(data):
            shadow[a + i] = b
        blocks.append((a, len(data)))
        STATS["txns"] += 1
    for a, n in rng.sample(blocks, len(blocks)):
        got = await eeprom_read(host, 3, 0x50, a, n)
        assert got == [shadow[a + i] for i in range(n)], f"addr {a}: {got}"
        STATS["txns"] += 1

    # wrong device address is NACKed, and STOP releases the bus
    _, ack = await i2c_xfer(host, 3, 0x51 << 1, start=1, stop=1)
    assert not ack
    await ClockCycles(dut.clk, 100)
    assert int(dut.p6.value) == 1 and int(dut.p7.value) == 1
    assert eep.mem[a] == shadow[a]
    eep.stop()
    dut._log.info(f"I2C: {eep.starts} STARTs, {eep.stops} STOPs, EEPROM contents match")


@cocotb.test()
async def test_all_lanes_concurrent(dut):
    """All four lanes running UART TX, UART RX, SPI and I2C at the same time."""
    host = await reset(dut)
    rng = random.Random(SEED + 6)
    eep = I2CEeprom(dut)
    spi_replies = []

    def reply(txn):
        v = rng.randrange(256)
        spi_replies.append(v)
        return v
    periph = SpiPeripheralMulti(dut, reply)

    await host.setup_lane(0, fw("uart_tx.pasm"), 3, UART_TX_CFG)
    await host.setup_lane(1, fw("uart_rx.pasm"), 2, UART_RX_CFG)
    await host.setup_lane(2, fw("spi_ctrl.pasm"), 2, SPI_CFG)
    await host.setup_lane(3, fw("i2c_ctrl.pasm"), 3, I2C_CFG)
    await host.enable(0b1111)

    tx_data = [rng.randrange(256) for _ in range(8)]
    rx_data = [rng.randrange(256) for _ in range(8)]
    tx_got = []

    async def terminal_rx():
        for _ in tx_data:
            tx_got.append(await uart_recv(dut, P_UART_TX, 6))

    async def terminal_tx():
        for b in rx_data:
            await uart_send(dut, P_UART_RX, b, 16)
            await ClockCycles(dut.clk, 1500)

    rx_got = []

    async def drain_rx():
        # the host empties lane 1's RX FIFO while it works on the other lanes
        for _ in rx_data:
            rx_got.append((await host.pop(1)) >> 24)

    t1 = cocotb.start_soon(terminal_rx())
    t2 = cocotb.start_soon(terminal_tx())
    t3 = cocotb.start_soon(drain_rx())

    # The host interleaves work for all lanes
    for b in tx_data:
        await host.push(0, b)
    spi_rx = await spi_xfer(host, 2, [0x9F, 0x00, 0x00])
    await eeprom_write(host, 3, 0x50, 0x10, [0xDE, 0xAD])
    got = await eeprom_read(host, 3, 0x50, 0x10, 2)
    await t2
    await t3
    await t1

    assert tx_got == tx_data
    assert rx_got == rx_data
    assert periph.received[-1] == [0x9F, 0x00, 0x00] and spi_rx == spi_replies[:3]
    assert got == [0xDE, 0xAD]
    STATS["txns"] += len(tx_data) + len(rx_data) + 3
    periph.stop()
    eep.stop()
    dut._log.info(f"4 lanes concurrently OK; randomized transactions so far: {STATS['txns']}")


@cocotb.test()
async def test_protocol_rates(dut):
    """Measure achieved rates at a 50 MHz clock with real-world settings."""
    host = await reset(dut)
    results = []

    # UART at 115200: div = 217 -> 434 cycles per bit
    await host.setup_lane(0, fw("uart_tx.pasm"), 217, UART_TX_CFG)
    await host.enable(0b0001)
    log = EdgeLog(dut.p0)
    recv = cocotb.start_soon(uart_recv(dut, P_UART_TX, 434))
    await host.push(0, 0x55)
    got = await recv
    log.stop()
    assert got == 0x55
    ts = [t for t, _ in log.edges]
    ivs = [b - a for a, b in zip(ts, ts[1:])]
    assert all(iv == 434 for iv in ivs), set(ivs)
    results.append(f"UART TX 115200: bit = 434 cycles -> {50e6/434:.0f} baud, jitter {jitter(ivs, 434)} cycles")

    # UART at its fastest: div = 1 -> 2 cycles per bit (25 Mbaud)
    await host.enable(0)
    await host.setup_lane(0, fw("uart_tx.pasm"), 1, UART_TX_CFG)
    await host.enable(0b0001)
    recv = cocotb.start_soon(uart_recv(dut, P_UART_TX, 2))
    await host.push(0, 0xA7)
    assert await recv == 0xA7
    results.append("UART TX max: 2 cycles per bit -> 25 Mbaud")
    await host.enable(0)

    # I2C at 100 kHz, 400 kHz and 1 MHz
    for div, name in [(100, "100 kHz"), (25, "400 kHz"), (10, "1 MHz")]:
        eep = I2CEeprom(dut)
        await host.setup_lane(3, fw("i2c_ctrl.pasm"), div, I2C_CFG)
        await host.enable(0b1000)
        log = EdgeLog(dut.p7)
        await eeprom_write(host, 3, 0x50, 0x00, [0x42])
        got = await eeprom_read(host, 3, 0x50, 0x00, 1)
        log.stop()
        eep.stop()
        await host.enable(0)
        assert got == [0x42]
        r, f = log.rising(), log.falling()
        per = [b - a for a, b in zip(r, r[1:]) if b - a <= 5 * div]
        high = [b - a for a, b in zip(r, [x for x in f if x > r[0]]) if b - a < 5 * div]
        assert per and all(p == 5 * div for p in per), set(per)
        thigh_us = min(high) * CLK_NS / 1000
        tlow_us = (5 * div - min(high)) * CLK_NS / 1000
        results.append(f"I2C {name}: SCL period {5*div} cycles -> {50e6/(5*div)/1e3:.0f} kHz, "
                       f"tHIGH {thigh_us:.2f} us, tLOW {tlow_us:.2f} us, jitter {jitter(per, 5*div)} cycles")

    # SPI at its fastest: div = 1 -> 6 cycles per bit
    periph = SpiPeripheralMulti(dut, lambda txn: 0xC3)
    await host.setup_lane(2, fw("spi_ctrl.pasm"), 1, SPI_CFG)
    await host.enable(0b0100)
    log = EdgeLog(dut.p2)
    assert await spi_xfer(host, 2, [0x3C]) == [0xC3]
    log.stop()
    periph.stop()
    r = log.rising()
    per = [b - a for a, b in zip(r, r[1:])]
    results.append(f"SPI max: SCLK period {per[0]} cycles -> {50/per[0]:.2f} MHz, jitter {jitter(per, 6)} cycles")

    for line in results:
        dut._log.info(line)
    dut._log.info(f"TOTAL randomized transactions checked: {STATS['txns']}")
