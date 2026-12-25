#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Measure how a driver halftones flat grays.

Usage: halftone-probe.py LAYOUT.json LABEL IMAGE BPP [LABEL IMAGE BPP ...]

LAYOUT.json comes from tests/make-probe-raster.py.  Each IMAGE is a page
image written by zjsdecode or xqxdecode for that probe page, with its
VIDEO_BPP.  For each one this prints:

- the share of dots inked for each ink level 0..255 (the tone curve);
- whether the dots repeat with a fixed period (an ordered dither) and, if
  they do, the threshold of each dot in the repeating tile, so the dither
  can be reproduced exactly.

Lines start with "probe LABEL". Needs numpy.
"""
import json
import sys
from collections import Counter

import numpy as np


def read_dots(path, bpp):
    """Return a 0/1 array of printed dots: 1200x600 for bpp 2, 600x600 for 1."""
    data = open(path, "rb").read()
    fields, pos = [], 2
    need = 2 if data[:2] == b"P4" else 3
    while len(fields) < need:
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while data[pos:pos + 1] not in (b"\n", b""):
                pos += 1
            continue
        start = pos
        while not data[pos:pos + 1].isspace():
            pos += 1
        fields.append(int(data[start:pos]))
    pos += 1
    w, h = fields[0], fields[1]
    if data[:2] == b"P4":
        bpl = (w + 7) // 8
        return np.unpackbits(np.frombuffer(data, np.uint8, bpl * h, pos)
                             .reshape(h, bpl), axis=1)[:, :w].astype(np.uint8), 1
    v = np.frombuffer(data, np.uint8, w * h, pos).reshape(h, w)
    if fields[2] == 3:      # two dots per value, 3 = white
        inv = (3 - v).astype(np.uint8)
        out = np.empty((h, 2 * w), np.uint8)
        out[:, 0::2] = (inv >> 1) & 1
        out[:, 1::2] = inv & 1
        return out, 2
    return (v < fields[2] // 2).astype(np.uint8), 1


def period(a, axis, limit=512):
    n = a.shape[axis]
    for p in range(1, min(limit, n // 2) + 1):
        if axis == 0:
            if np.array_equal(a[p:], a[:-p]):
                return p
        else:
            if np.array_equal(a[:, p:], a[:, :-p]):
                return p
    return None


def main():
    lay = json.load(open(sys.argv[1]))
    args = sys.argv[2:]
    for i in range(0, len(args), 3):
        label, path, bpp = args[i], args[i + 1], int(args[i + 2])
        try:
            dots, _ = read_dots(path, bpp)
        except (OSError, ValueError, IndexError) as e:
            print("probe %s: cannot read %s: %s" % (label, path, e))
            continue
        dpi_x = 600 if bpp == 1 else 1200
        sx = dpi_x / lay["xres"]
        sy = 600 / lay["yres"]
        rows = np.nonzero(dots.any(axis=1))[0]
        cols = np.nonzero(dots.any(axis=0))[0]
        if not len(rows):
            print("probe %s: blank page" % label)
            continue
        fx0, fy0 = lay["frame"][0], lay["frame"][1]
        ox = cols[0] - fx0 * sx
        oy = rows[0] - fy0 * sy
        print("probe %s: image %dx%d dots, %d dpi across; raster origin at %+d,%+d dots"
              % (label, dots.shape[1], dots.shape[0], dpi_x, ox, oy))
        trim = 16
        cover = {}
        per = Counter()
        subs = {}
        for k, x0, y0, pw, ph in lay["patches"]:
            X0 = int(round(ox + (x0 + trim) * sx))
            Y0 = int(round(oy + (y0 + trim) * sy))
            X1 = int(round(ox + (x0 + pw - trim) * sx))
            Y1 = int(round(oy + (y0 + ph - trim) * sy))
            X0, Y0 = max(X0, 0), max(Y0, 0)
            sub = dots[Y0:Y1, X0:X1]
            if sub.size == 0:
                continue
            cover[k] = float(sub.mean())
            subs[k] = (X0, Y0, sub)
            if 0.0 < cover[k] < 1.0:
                per[(period(sub, 1), period(sub, 0))] += 1
        print("probe %s: share of dots inked for ink level 0..255:" % label)
        for r in range(0, 256, 16):
            print("probe %s tone %3d: %s" % (label, r, " ".join(
                "%.3f" % cover.get(k, -1) for k in range(r, r + 16))))
        print("probe %s: repeat (across, down) in partly inked patches: %s"
              % (label, ", ".join("%s x%d" % (p, n) for p, n in per.most_common(8))))
        if not per:
            continue
        (px, py), n = per.most_common(1)[0]
        if px is None or py is None or n < len(per) and n < sum(per.values()) * 0.8:
            print("probe %s: no single repeating tile; not an ordered dither" % label)
            continue
        # Work in 600 dpi cells, in sheet coordinates.  With 2 bits per
        # cell (bpp 2) a cell's value is 0..3: left dot is the high bit.
        cpd = 2 if dpi_x == 1200 else 1             # dots per cell across
        rx, ry = lay.get("raster_on_page", [0, 0])
        sheet_x0 = int(round(rx * sx - ox))         # sheet dot of image x=0
        sheet_y0 = int(round(ry * sy - oy))
        if px % cpd or sheet_x0 % cpd:
            print("probe %s: tile is not whole cells; cannot tabulate" % label)
            continue
        tw, th = px // cpd, py
        val = np.full((256, th, tw), -1, np.int16)
        for k, (X0, Y0, sub) in subs.items():
            h, w = sub.shape
            if (X0 + sheet_x0) % cpd:                  # start on a cell edge
                X0 += 1
                sub = sub[:, 1:]
                w -= 1
            if h < th or w < px:
                continue
            blk = sub[:th, :px].astype(np.int16)
            if cpd == 2:
                cells = blk[:, 0::2] * 2 + blk[:, 1::2]
            else:
                cells = blk * 3
            cy = (Y0 + sheet_y0 + np.arange(th)) % th
            cx = ((X0 + sheet_x0) // cpd + np.arange(tw)) % tw
            t = np.zeros((th, tw), np.int16)
            t[np.ix_(cy, cx)] = cells
            # Check the whole patch repeats this tile.
            reps = np.tile(blk, (h // th + 1, w // px + 1))[:h, :w]
            if not np.array_equal(reps, sub.astype(np.int16)):
                print("probe %s: level %d does not repeat the tile" % (label, k))
            val[k] = t
        steps = (1, 2, 3) if cpd == 2 else (3,)
        thr = np.full((th, tw, len(steps)), 256, np.int32)
        bad = 0
        for y in range(th):
            for x in range(tw):
                col = val[:, y, x]
                for n, st in enumerate(steps):
                    seen = [k for k in range(256) if col[k] >= st]
                    thr[y, x, n] = min(seen) if seen else 256
                prev = 0
                for k in range(256):
                    if col[k] < 0:
                        continue
                    if col[k] < prev:
                        bad += 1
                    prev = max(prev, col[k])
                # Values must step 0,1,2,3 (or 0,3): a cell that jumps from
                # 1 (right dot) to 2 (left dot) is fine as long as it grows.
        print("probe %s: ordered dither, tile %d x %d cells of 600 dpi (%d dots each), "
              "sheet origin; levels where a cell's value drops: %d"
              % (label, tw, th, cpd, bad))
        seq = Counter()
        for y in range(th):
            for x in range(tw):
                seq[tuple(sorted(set(int(v) for v in val[:, y, x] if v >= 0)))] += 1
        print("probe %s: cell values seen: %s" % (label, dict(seq)))
        print("probe %s: thresholds = lowest ink level giving value 1, 2, 3 (hex; 100 = never)" % label)
        for y in range(th):
            print("probe %s thr %2d: %s" % (label, y, " ".join(
                ".".join("%02x" % v if v < 256 else "--" for v in thr[y, x]) for x in range(tw))))

main()
