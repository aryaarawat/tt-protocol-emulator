#!/usr/bin/env python3
"""PC-side host for the protocol emulator on the Urbana FPGA build.

Talks to the chip's host port through the USB-UART bridge (fpga/uart_bridge.v):
each 6-byte frame sent gets a 4-byte reply.

    pip install pyserial
    python3 fpga/pemu_host.py /dev/ttyUSB1 id
    python3 fpga/pemu_host.py /dev/ttyUSB1 uart-loopback   # jumper P0 -> P1
    python3 fpga/pemu_host.py /dev/ttyUSB1 eeprom          # 24Cxx on P6/P7
"""
import os
import sys

import serial

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "firmware"))
from pemu_asm import assemble  # noqa: E402

FW = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "firmware")
CLK_HZ = 100_000_000


class Pemu:
    def __init__(self, port):
        self.s = serial.Serial(port, 115200, timeout=1)

    def _frame(self, cmd, addr, data):
        self.s.write(bytes([cmd, addr]) + (data & 0xFFFFFFFF).to_bytes(4, "big"))
        r = self.s.read(4)
        if len(r) != 4:
            raise IOError("no reply from bridge")
        return int.from_bytes(r, "big")

    def write(self, addr, data):
        self._frame(0x80, addr, data)

    def read(self, addr):
        return self._frame(0x00, addr, 0)

    def status(self, lane):
        s = self.read(0x80 + 8 * lane + 3)
        return {"state": s & 7, "tx": (s >> 4) & 7, "rx": (s >> 8) & 7}

    def load(self, lane, path, div, cfg):
        src = open(os.path.join(FW, path)).read()
        for i, w in enumerate(assemble(src)):
            self.write(lane * 0x20 + i, w)
        self.write(0x80 + 8 * lane + 1, div)
        self.write(0x80 + 8 * lane + 2, cfg)

    def enable(self, mask):
        self.write(0xC0, mask)

    def push(self, lane, word):
        while self.status(lane)["tx"] >= 4:
            pass
        self.write(0x80 + 8 * lane, word)

    def pop(self, lane, tries=1000):
        for _ in range(tries):
            if self.status(lane)["rx"]:
                return self.read(0x80 + 8 * lane)
        raise IOError(f"lane {lane}: nothing received")

    # ---- I2C helpers (firmware/i2c_ctrl.pasm, SDA = P6, SCL = P7) ----
    def i2c(self, byte, start=0, stop=0, ack_bit=1):
        self.push(3, (start << 31) | (byte << 23) | (ack_bit << 22) | (stop << 21))
        r = self.pop(3)
        return (r >> 1) & 0xFF, (r & 1) == 0


def main():
    p = Pemu(sys.argv[1])
    cmd = sys.argv[2] if len(sys.argv) > 2 else "id"
    if cmd == "id":
        print(f"ID register: 0x{p.read(0xC2):08X} (expect 0x50454D31)")
    elif cmd == "uart-loopback":
        # lane 0 transmits on P0, lane 1 receives on P1, 115200 baud
        p.enable(0)
        p.load(0, "uart_tx.pasm", CLK_HZ // (2 * 115200), 0)
        p.load(1, "uart_rx.pasm", CLK_HZ // (8 * 115200), 1 << 3)
        p.enable(0b0011)
        msg = b"protocol emulator"
        for b in msg:
            p.push(0, b)
        got = bytes((p.pop(1) >> 24) & 0xFF for _ in msg)
        print("sent", msg, "got", got, "OK" if got == msg else "MISMATCH")
    elif cmd == "eeprom":
        # 24Cxx EEPROM at 0x50, 100 kHz
        p.enable(0)
        cfg = 6 | (6 << 3) | (1 << 6) | (1 << 7) | (1 << 8)
        p.load(3, "i2c_ctrl.pasm", CLK_HZ // (5 * 100_000), cfg)
        p.enable(0b1000)
        data = [0x50, 0x45, 0x4D, 0x55]
        assert p.i2c(0xA0, start=1)[1], "no ACK from EEPROM"
        p.i2c(0x00)
        for i, b in enumerate(data):
            p.i2c(b, stop=int(i == len(data) - 1))
        import time
        time.sleep(0.01)                      # EEPROM write cycle
        p.i2c(0xA0, start=1)
        p.i2c(0x00)
        p.i2c(0xA1, start=1)
        got = [p.i2c(0xFF, ack_bit=int(i == 3), stop=int(i == 3))[0] for i in range(4)]
        print("wrote", data, "read", got, "OK" if got == data else "MISMATCH")


if __name__ == "__main__":
    main()
