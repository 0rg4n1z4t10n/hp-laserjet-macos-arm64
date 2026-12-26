#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Write a deterministic P5 PGM page for the output corpus: gray steps, a
smooth ramp, solid black and white blocks, thin lines and noise, so every
halftone path is used.

Usage: make-gray.py WIDTH HEIGHT > out.pgm
"""
import sys

w, h = int(sys.argv[1]), int(sys.argv[2])
out = sys.stdout.buffer
out.write(b"P5\n%d %d\n255\n" % (w, h))
seed = 4321
for y in range(h):
    row = bytearray(w)
    band = y * 6 // h
    for x in range(w):
        if band == 0:
            v = 255 - (x * 10 // w) * 25
        elif band == 1:
            v = 255 - x * 255 // max(w - 1, 1)
        elif band == 2:
            v = 0 if (x * 8 // w) % 2 == 0 else 255
        elif band == 3:
            v = 0 if x % 37 == 0 or y % 29 == 0 else 200
        elif band == 4:
            seed = (seed * 1103515245 + 12345) & 0x7fffffff
            v = (seed >> 16) & 0xff
        else:
            v = 128 if (x // 50 + y // 50) % 2 else 64
        row[x] = v
    out.write(row)
