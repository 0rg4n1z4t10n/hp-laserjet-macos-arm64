#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check a decoded page of tests/testpage.pdf.

Usage: check-page.py PAGE_IMAGE PAGE_NUMBER ULX ULY

PAGE_IMAGE is what zjsdecode (-d, a 2-bit PGM at 600x600 dpi, 3 = white)
or xqxdecode (-d, a 1-bit PBM at 1200x600 dpi, 1 = black) wrote.
ULX/ULY are the page's top-left clip in 1200x600 dpi units, after the
filter's rounding (ZJS: 192 96; XQX Letter: 176 84).

The test page is drawn in PostScript points from the bottom-left corner
of a US Letter sheet; this script checks a few regions of it for the
expected amount of toner.  Plain Python, no third-party modules.
"""

import sys

PAGE_H_PT = 792.0


def read_netpbm(path):
    data = open(path, "rb").read()
    fields, pos = [], 0
    while len(fields) < (3 if data[:2] == b"P4" else 4):
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while data[pos:pos + 1] not in (b"\n", b""):
                pos += 1
            continue
        start = pos
        while not data[pos:pos + 1].isspace():
            pos += 1
        fields.append(data[start:pos])
    pos += 1
    magic = fields[0]
    w, h = int(fields[1]), int(fields[2])
    return magic, w, h, data[pos:]


class Page:
    def __init__(self, path, ulx, uly):
        self.magic, self.w, self.h, self.pix = read_netpbm(path)
        self.ulx, self.uly = ulx, uly
        if self.magic == b"P5":
            self.xres = 600          # one PGM pixel = two 1200 dpi dots
            self.maxval = 3
        elif self.magic == b"P4":
            self.xres = 1200
            self.bpl = (self.w + 7) // 8
        else:
            raise SystemExit("unsupported image format %r" % self.magic)

    def ink_at(self, col, row):
        if col < 0 or row < 0 or col >= self.w or row >= self.h:
            return 0.0
        if self.magic == b"P5":
            return (self.maxval - self.pix[row * self.w + col]) / self.maxval
        byte = self.pix[row * self.bpl + col // 8]
        return float((byte >> (7 - col % 8)) & 1)

    def ink(self, x0, y0, x1, y1, step=3):
        """Mean toner (0..1) over a rectangle given in points."""
        c0 = int((x0 / 72.0 * 1200 - self.ulx) * self.xres / 1200)
        c1 = int((x1 / 72.0 * 1200 - self.ulx) * self.xres / 1200)
        r0 = int((PAGE_H_PT - y1) / 72.0 * 600 - self.uly)
        r1 = int((PAGE_H_PT - y0) / 72.0 * 600 - self.uly)
        total = n = 0
        for r in range(r0, r1, step):
            for c in range(c0, c1, step):
                total += self.ink_at(c, r)
                n += 1
        return total / n if n else 0.0


def main():
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    path, pageno = sys.argv[1], int(sys.argv[2])
    pg = Page(path, int(sys.argv[3]), int(sys.argv[4]))
    failures = []

    def expect(name, value, lo, hi):
        ok = lo <= value <= hi
        print("  %-34s %.3f  (want %.2f..%.2f)  %s"
              % (name, value, lo, hi, "ok" if ok else "FAIL"))
        if not ok:
            failures.append(name)

    print("%s: %dx%d %s" % (path, pg.w, pg.h, pg.magic.decode()))
    # 8.5x11 in minus the clip must still be most of the sheet.
    want_w = (10200 - 2 * pg.ulx) * pg.xres // 1200
    if pg.w < want_w - 16 or pg.h < 6600 - 2 * pg.uly - 16:
        failures.append("page size")
        print("  page size FAIL (expected about %dx%d)"
              % (want_w, 6600 - 2 * pg.uly))

    if pageno == 1:
        expect("solid black block", pg.ink(76, 124, 212, 260), 0.97, 1.0)
        expect("blank gap", pg.ink(225, 140, 290, 250), 0.0, 0.01)
        expect("blank strip left of frame", pg.ink(13, 100, 16, 700), 0.0, 0.01)
        expect("frame line", pg.ink(16.5, 100, 19.5, 700), 0.05, 0.6)
        expect("checkerboard", pg.ink(301, 121, 443, 263), 0.35, 0.65)
        # Grays are sampled every 7th dot, a step that shares no factor
        # with the size of HP's halftone tiles, so the samples don't alias.
        # HP's halftone prints a 50% gray at about a third coverage.
        ramp = [pg.ink(74 + 40 * i, 524, 106 + 40 * i, 588, step=7) for i in range(11)]
        expect("gray ramp 0%", ramp[0], 0.0, 0.03)
        expect("gray ramp 50%", ramp[5], 0.25, 0.70)
        expect("gray ramp 100%", ramp[10], 0.97, 1.0)
        mono = all(ramp[i + 1] >= ramp[i] - 0.02 for i in range(10))
        print("  gray ramp steps %s  %s"
              % (" ".join("%.2f" % v for v in ramp), "ok" if mono else "FAIL"))
        if not mono:
            failures.append("gray ramp order")
        expect("title text", pg.ink(72, 700, 330, 720), 0.10, 0.70)
    elif pageno == 2:
        expect("50% gray box", pg.ink(80, 308, 532, 492, step=7), 0.25, 0.65)
        expect("blank area", pg.ink(72, 100, 540, 280), 0.0, 0.01)
        expect("heading text", pg.ink(72, 600, 260, 640), 0.10, 0.80)
    else:
        raise SystemExit("unknown page %d" % pageno)

    if failures:
        print("FAILED: " + ", ".join(failures))
        sys.exit(1)
    print("page %d ok" % pageno)


if __name__ == "__main__":
    main()
