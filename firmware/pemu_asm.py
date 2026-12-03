#!/usr/bin/env python3
"""Assembler for the protocol emulator lane ISA.

Syntax (one instruction per line, ';' starts a comment):

    .define NAME value      symbolic constant (pin numbers, etc.)
    label:
    nop
    jmp [cond,] label       cond: !x (X==0), x-- (X!=0, then X--), pin, !pin
    wait PIN, low|high
    in pins, n
    push
    drive PIN|out, low|high|release|toggle
    out pins|x, n
    pull
    set x, value
    halt [irq]

Any instruction may end with [d] to wait d extra ticks (0-31) afterwards.

Usage: pemu_asm.py prog.pasm  -> prints one hex word per line
"""

import re
import sys

OPS = {"nop": 0, "jmp": 1, "wait": 2, "in": 3, "push": 4, "drive": 6,
       "out": 7, "pull": 9, "set": 12, "halt": 21}
CONDS = {"": 0, "!x": 1, "x--": 2, "pin": 3, "!pin": 4}
ACTS = {"low": 0, "high": 1, "release": 2, "toggle": 3}
MAX_WORDS = 32


class AsmError(Exception):
    pass


def _num(tok, defs):
    tok = tok.strip()
    if tok in defs:
        return defs[tok]
    try:
        return int(tok, 0)
    except ValueError:
        raise AsmError(f"unknown value '{tok}'")


def assemble(src):
    """Assemble source text and return a list of 24-bit instruction words."""
    defs, labels, lines = {}, {}, []

    # pass 1: labels and defines
    for lineno, raw in enumerate(src.splitlines(), 1):
        line = raw.split(";", 1)[0].strip()
        if not line:
            continue
        if line.startswith(".define"):
            _, name, val = line.split()
            defs[name] = int(val, 0)
            continue
        while ":" in line:
            label, line = line.split(":", 1)
            labels[label.strip()] = len(lines)
            line = line.strip()
        if line:
            lines.append((lineno, line))

    # pass 2: encode
    words = []
    for lineno, line in lines:
        try:
            words.append(_encode(line, defs, labels))
        except AsmError as e:
            raise AsmError(f"line {lineno}: {e}") from None
    if len(words) > MAX_WORDS:
        raise AsmError(f"program has {len(words)} words, max {MAX_WORDS}")
    return words


def _encode(line, defs, labels):
    dly = 0
    m = re.search(r"\[(\w+)\]\s*$", line)
    if m:
        dly = _num(m.group(1), defs)
        if not 0 <= dly <= 31:
            raise AsmError("delay must be 0-31")
        line = line[: m.start()].strip()

    parts = line.split(None, 1)
    mnem = parts[0].lower()
    args = [a.strip() for a in parts[1].split(",")] if len(parts) > 1 else []
    if mnem not in OPS:
        raise AsmError(f"unknown instruction '{mnem}'")
    op, arg = OPS[mnem], 0

    def pin(tok):
        v = _num(tok, defs)
        if not 0 <= v <= 7:
            raise AsmError("pin must be 0-7")
        return v

    def count(tok):
        v = _num(tok, defs)
        if not 1 <= v <= 32:
            raise AsmError("bit count must be 1-32")
        return v & 31

    if mnem == "jmp":
        cond, target = ("", args[0]) if len(args) == 1 else (args[0].lower(), args[1])
        if cond not in CONDS:
            raise AsmError(f"unknown jump condition '{cond}'")
        if target not in labels:
            raise AsmError(f"unknown label '{target}'")
        arg = (CONDS[cond] << 7) | labels[target]
    elif mnem == "wait":
        pol = {"low": 0, "high": 1}[args[1].lower()]
        arg = (pin(args[0]) << 6) | (pol << 5)
    elif mnem == "in":
        if args[0].lower() != "pins":
            raise AsmError("in source must be pins")
        arg = count(args[1]) << 3
    elif mnem == "out":
        dst = {"pins": 0, "x": 1}[args[0].lower()]
        arg = (dst << 8) | (count(args[1]) << 3)
    elif mnem == "drive":
        act = ACTS[args[1].lower()]
        if args[0].lower() == "out":
            arg = (act << 4) | (1 << 3)
        else:
            arg = (pin(args[0]) << 6) | (act << 4)
    elif mnem == "set":
        if args[0].lower() != "x":
            raise AsmError("set destination must be x")
        v = _num(args[1], defs)
        if not 0 <= v <= 255:
            raise AsmError("set value must be 0-255")
        arg = (1 << 8) | v
    elif mnem == "halt":
        arg = (1 << 10) if args and args[0].lower() == "irq" else 0

    return (op << 19) | (dly << 14) | arg


def assemble_file(path):
    with open(path) as f:
        return assemble(f.read())


if __name__ == "__main__":
    for w in assemble_file(sys.argv[1]):
        print(f"{w:06X}")
