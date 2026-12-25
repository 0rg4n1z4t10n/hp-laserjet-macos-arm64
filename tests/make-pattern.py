#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Write a deterministic multi-page P4 PBM for the golden tests.

Usage: make-pattern.py WIDTH HEIGHT PAGES > out.pbm

Each page has solid blocks, thin lines, a checkerboard and a block of
pseudo-random noise (a fixed linear congruential generator), so the JBIG
encoder sees typical and atypical lines and long runs of white.
"""
import sys


def page(w, h, n):
    bpl = (w + 7) // 8
    rows = []
    seed = 12345 + n
    for y in range(h):
        row = bytearray(bpl)
        # frame
        if y < 8 or y >= h - 8:
            row[:] = b"\xff" * bpl
        else:
            row[0] |= 0xff
            row[-1] |= 0xff
        # solid block, position depends on page
        if (600 + 300 * n) <= y < (1400 + 300 * n):
            for b in range(20 + 10 * n, 160 + 10 * n):
                if b < bpl:
                    row[b] = 0xff
        # horizontal hairlines every 97 rows
        if y % 97 == 0:
            for b in range(bpl // 2, bpl - 20):
                row[b] = 0xff
        # checkerboard band
        if 2000 <= y < 2600:
            v = 0xf0 if (y // 4) % 2 else 0x0f
            for b in range(200, 900):
                if b < bpl:
                    row[b] = v
        # noise band
        if 3000 <= y < 3600:
            for b in range(100, min(bpl - 100, 1100)):
                seed = (seed * 1103515245 + 12345) & 0x7fffffff
                row[b] = (seed >> 16) & 0xff
        rows.append(bytes(row))
    return b"".join(rows)


def main():
    w, h, pages = (int(a) for a in sys.argv[1:4])
    out = sys.stdout.buffer
    for n in range(pages):
        out.write(b"P4\n%d %d\n" % (w, h))
        out.write(page(w, h, n))


if __name__ == "__main__":
    main()
