#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Write a two-page PDF for comparing printer output with HP's drivers.

Usage: make-oracle-pdf.py WIDTH_PT HEIGHT_PT OUT.pdf

Page 1 is black and white only (no gray, so no halftoning is involved):
a frame 18 pt inside the sheet edge, thin and thick lines, solid boxes,
a checkerboard of 1 pt squares and some text.  Every mark lies well inside
the area all these printers can print, so the whole of it should survive
clipping.  Page 2 has gray steps from 10% to 90% next to solid black, for
comparing halftone darkness.  Plain Python, no third-party modules.
"""
import sys

w, h, out = float(sys.argv[1]), float(sys.argv[2]), sys.argv[3]


def page1():
    s = ["0 g 0 G"]
    # frame
    s.append("2 w 18 18 %.2f %.2f re S" % (w - 36, h - 36))
    # lines of increasing width
    y = h - 60
    for lw in (0.24, 0.5, 1, 2, 4):
        s.append("%.2f w 40 %.2f m %.2f %.2f l S" % (lw, y, w - 40, y))
        y -= 14
    # vertical lines
    x = 40
    for lw in (0.24, 0.5, 1, 2, 4):
        s.append("%.2f w %.2f 120 m %.2f %.2f l S" % (lw, x, x, h - 140))
        x += 14
    # solid boxes
    s.append("140 %.2f 100 60 re f" % (h - 220))
    s.append("260 %.2f 30 120 re f" % (h - 280))
    # checkerboard of 1 pt squares, 72 x 72 pt
    for i in range(72):
        for j in range(72):
            if (i + j) % 2 == 0:
                s.append("%d %d 1 1 re" % (140 + i, 200 + j))
    s.append("f")
    # text
    s.append("BT /F1 24 Tf 140 %.2f Td (HP oracle page 1 ABCxyz 0123) Tj ET" % (h - 320))
    s.append("BT /F1 8 Tf 140 %.2f Td (Small text: the quick brown fox jumps over the lazy dog.) Tj ET" % (h - 340))
    # corner marks 30 pt in
    for cx, cy in ((30, 30), (w - 30, 30), (30, h - 30), (w - 30, h - 30)):
        s.append("1 w %.2f %.2f m %.2f %.2f l S %.2f %.2f m %.2f %.2f l S" %
                 (cx - 6, cy, cx + 6, cy, cx, cy - 6, cx, cy + 6))
    return "\n".join(s)


def page2():
    s = []
    for k in range(9):
        g = 1 - (k + 1) / 10.0
        s.append("%.2f g 60 %.2f 200 50 re f" % (g, h - 100 - k * 60))
        s.append("0 g 280 %.2f 50 50 re f" % (h - 100 - k * 60))
    s.append("0 g BT /F1 18 Tf 60 60 Td (HP oracle page 2 gray steps) Tj ET")
    return "\n".join(s)


objs = []


def add(o):
    objs.append(o)
    return len(objs)


font = add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
contents = [page1(), page2()]
page_ids = []
objs.append(None)  # placeholder for Pages, index fixed later
pages_obj = len(objs)
for c in contents:
    data = c.encode()
    cid = add("<< /Length %d >>\nstream\n%s\nendstream" % (len(data), c))
    pid = add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %.2f %.2f] "
              "/Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>"
              % (pages_obj, w, h, font, cid))
    page_ids.append(pid)
objs[pages_obj - 1] = "<< /Type /Pages /Kids [%s] /Count %d >>" % (
    " ".join("%d 0 R" % p for p in page_ids), len(page_ids))
cat = add("<< /Type /Catalog /Pages %d 0 R >>" % pages_obj)

buf = bytearray(b"%PDF-1.4\n")
offs = []
for i, o in enumerate(objs, 1):
    offs.append(len(buf))
    buf += ("%d 0 obj\n%s\nendobj\n" % (i, o)).encode()
xref = len(buf)
buf += ("xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)).encode()
for o in offs:
    buf += ("%010d 00000 n \n" % o).encode()
buf += ("trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n"
        % (len(objs) + 1, cat, xref)).encode()
open(out, "wb").write(buf)
