#!/usr/bin/env python3
"""Marks a DLL as one of Wine's own: Wine looks for a native side only behind those."""
import struct
import sys

with open(sys.argv[1], "r+b") as f:
    header = f.read(64)
    assert header[:2] == b"MZ" and struct.unpack_from("<I", header, 60)[0] >= 96, "no room for the mark"
    f.seek(64)
    f.write(b"Wine builtin DLL".ljust(32, b"\0"))
