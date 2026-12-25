#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare our printer stream with HP's for the same pages.

Usage: oracle-compare.py CASE_DIR DECODE_DIR

CASE_DIR holds hp.decoded.txt and ours.decoded.txt (zjsdecode or xqxdecode
text output).  DECODE_DIR holds the page images the decoders wrote
(hp-NN-*.pgm|pbm and ours-NN-*.pgm|pbm).

The first line printed is a one-line verdict; details follow.  Images are
brought to a common 600x600 dpi grid where each cell holds 0, 1 or 2 dots
(1200 dpi across), then aligned on their ink before comparing, because the
two drivers may clip the page edges differently.  Needs numpy.
"""
import glob
import os
import re
import sys

import numpy as np

case_dir, dec_dir = sys.argv[1], sys.argv[2]

# Settings that describe the job, not the image data; compared by name.
SKIP = re.compile(r"^(XQXI_END|XQXI_BIH|Data)$")


def parse_decoded(path):
    doc = {"pjl": [], "start_doc": {}, "pages": [], "lang": None}
    cur = None
    try:
        lines = open(path, errors="replace").read().splitlines()
    except OSError:
        return doc
    for ln in lines:
        if ln.startswith("@PJL"):
            doc["pjl"].append(ln.strip())
            continue
        if ln.startswith("ZJS_MAGIC"):
            doc["lang"] = "ZjStream"
        elif ln.startswith("XQX_MAGIC"):
            doc["lang"] = "XQX"
        if not ln.startswith("\t"):
            name = ln.split(",")[0].split("(")[0].strip()
            if name in ("ZJT_START_DOC", "XQX_START_DOC"):
                cur = doc["start_doc"]
                m = re.search(r"reserved=(0x[0-9a-f]+)", ln)
                if m:
                    cur["(reserved)"] = int(m.group(1), 16)
            elif name in ("ZJT_START_PAGE", "XQX_START_PAGE"):
                cur = {}
                m = re.search(r"reserved=(0x[0-9a-f]+)", ln)
                if m:
                    cur["(reserved)"] = int(m.group(1), 16)
                doc["pages"].append(cur)
            else:
                cur = None if name not in ("ZJT_JBIG_BIH", "XQX_START_PLANE") else cur
            continue
        m = re.match(r"\t(\S+), (\d+) \(0x", ln)
        if m and cur is not None and not SKIP.match(m.group(1)):
            cur.setdefault(m.group(1), int(m.group(2)))
        m = re.search(r"XY = (\d+) x (\d+)", ln)
        if m and doc["pages"]:
            doc["pages"][-1]["(jbig width)"] = int(m.group(1))
            doc["pages"][-1]["(jbig height)"] = int(m.group(2))
        m = re.search(r"L0 = (\d+), MX = (\d+)", ln)
        if m and doc["pages"]:
            doc["pages"][-1]["(jbig L0)"] = int(m.group(1))
            doc["pages"][-1]["(jbig MX)"] = int(m.group(2))
        m = re.search(r"Options = \d+\s+(.*)", ln)
        if m and doc["pages"]:
            doc["pages"][-1]["(jbig options)"] = m.group(1).strip()
    return doc


def read_image(path, bpp=2):
    """Return a uint8 array, 600x600 dpi cells holding 0..2 dots of ink.

    bpp is the page's VIDEO_BPP: 2 means a 1200x600 bitmap (two dots per
    cell), 1 means a plain 600x600 bitmap, where a dot fills its cell."""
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
    if data[:2] == b"P4":                       # 1 = black
        bpl = (w + 7) // 8
        bits = np.unpackbits(np.frombuffer(data, np.uint8, bpl * h, pos).reshape(h, bpl), axis=1)[:, :w]
        if bpp == 1:                            # 600x600
            return (bits * 2).astype(np.uint8)
        if w % 2:
            bits = np.pad(bits, ((0, 0), (0, 1)))
        return (bits[:, 0::2] + bits[:, 1::2]).astype(np.uint8)
    maxval = fields[2]
    v = np.frombuffer(data, np.uint8, w * h, pos).reshape(h, w)
    if maxval == 3:                             # 2 bits = 2 dots, 1 = white
        inv = (3 - v).astype(np.uint8)
        return ((inv & 1) + ((inv >> 1) & 1)).astype(np.uint8)
    return np.round((maxval - v.astype(np.float32)) / maxval * 2).astype(np.uint8)


def best_shift(a, b, axis, span=240):
    pa = a.sum(axis=axis).astype(np.float64)
    pb = b.sum(axis=axis).astype(np.float64)
    best, best_s = None, 0
    for s in range(-span, span + 1):
        if s >= 0:
            x, y = pa[s:], pb[:len(pa) - s]
        else:
            x, y = pa[:s], pb[-s:]
        n = min(len(x), len(y))
        if n < 100:
            continue
        d = np.abs(x[:n] - y[:n]).sum()
        if best is None or d < best:
            best, best_s = d, s
    return best_s


def overlap(a, b, dy, dx):
    """Crop a and b so that a[y+dy, x+dx] lines up with b[y, x]."""
    ay0, by0 = max(dy, 0), max(-dy, 0)
    ax0, bx0 = max(dx, 0), max(-dx, 0)
    h = min(a.shape[0] - ay0, b.shape[0] - by0)
    w = min(a.shape[1] - ax0, b.shape[1] - bx0)
    return a[ay0:ay0 + h, ax0:ax0 + w], b[by0:by0 + h, bx0:bx0 + w]


def blocks(x, n):
    h, w = (x.shape[0] // n) * n, (x.shape[1] // n) * n
    return x[:h, :w].reshape(h // n, n, w // n, n).mean(axis=(1, 3)) / 2.0


hp = parse_decoded(os.path.join(case_dir, "hp.decoded.txt"))
us = parse_decoded(os.path.join(case_dir, "ours.decoded.txt"))
out, problems = [], []

out.append("language: HP %s, ours %s" % (hp["lang"], us["lang"]))
if hp["lang"] != us["lang"]:
    problems.append("language differs")
out.append("PJL only in HP's stream: %s" % [l for l in hp["pjl"] if l not in us["pjl"]])
out.append("PJL only in ours:        %s" % [l for l in us["pjl"] if l not in hp["pjl"]])


def diff_items(label, a, b):
    keys = sorted(set(a) | set(b))
    d = [(k, a.get(k), b.get(k)) for k in keys if a.get(k) != b.get(k)]
    for k, x, y in d:
        out.append("  %s %-24s HP %-12s ours %s" % (label, k, x, y))
    return d


out.append("document settings that differ:")
dd = diff_items("doc", hp["start_doc"], us["start_doc"])
if dd:
    problems.append("%d document setting(s) differ" % len(dd))
out.append("pages: HP %d, ours %d" % (len(hp["pages"]), len(us["pages"])))
if len(hp["pages"]) != len(us["pages"]):
    problems.append("page count differs")
for i, (a, b) in enumerate(zip(hp["pages"], us["pages"]), 1):
    out.append("page %d settings that differ:" % i)
    d = diff_items("p%d" % i, a, b)
    if d:
        names = [k for k, _, _ in d]
        problems.append("page %d: %d setting(s) differ (%s%s)" % (
            i, len(d), ", ".join(names[:5]), ", ..." if len(names) > 5 else ""))

hp_imgs = sorted(glob.glob(os.path.join(dec_dir, "hp-*.p?m")))
us_imgs = sorted(glob.glob(os.path.join(dec_dir, "ours-*.p?m")))
dots = []
def page_bpp(doc, i):
    if i - 1 < len(doc["pages"]):
        pg = doc["pages"][i - 1]
        for k in ("ZJI_VIDEO_BPP", "XQXI_VIDEO_BPP"):
            if k in pg:
                return int(pg[k])
    return 2


for i, (fa, fb) in enumerate(zip(hp_imgs, us_imgs), 1):
    a, b = read_image(fa, page_bpp(hp, i)), read_image(fb, page_bpp(us, i))
    dy = best_shift(a, b, 1)
    dx = best_shift(a, b, 0)
    ca, cb = overlap(a, b, dy, dx)
    ink = (ca > 0) | (cb > 0)
    same = (ca == cb) & ink
    agree = same.sum() / max(ink.sum(), 1)
    near = (np.abs(ca.astype(int) - cb.astype(int)) <= 1) & ink
    ba, bb = blocks(ca, 16), blocks(cb, 16)
    bd = np.abs(ba - bb)
    cov_a, cov_b = a.mean() / 2, b.mean() / 2
    # ink of HP's that falls outside our image (lost to our clipping) and v.v.
    lost_a = a.sum() - ca.sum()
    lost_b = b.sum() - cb.sum()
    out.append("page %d image: HP %dx%d, ours %dx%d (600 dpi cells); ours is offset %+d,%+d from HP's"
               % (i, a.shape[1], a.shape[0], b.shape[1], b.shape[0], -dx, -dy))
    out.append("  ink coverage HP %.4f ours %.4f; dots outside the shared area HP %d ours %d"
               % (cov_a, cov_b, lost_a, lost_b))
    out.append("  inked cells identical %.2f%%, within one dot %.2f%%"
               % (100 * agree, 100 * near.sum() / max(ink.sum(), 1)))
    out.append("  darkness per 1/37 inch block: mean difference %.4f, worst %.4f"
               % (bd.mean(), bd.max() if bd.size else 0))
    # Tone: for areas of even gray in HP's output, how dark ours is.  Blocks
    # of 1/37 inch grouped by HP's darkness; only groups with many blocks
    # (the gray steps on page 2) are shown.
    if ba.size:
        bins = np.round(ba * 20) / 20
        tone = []
        for v in np.unique(bins):
            if 0.02 < v < 0.98:
                sel = bins == v
                if sel.sum() >= 200:
                    tone.append("%.2f->%.2f" % (ba[sel].mean(), bb[sel].mean()))
        if tone:
            out.append("  gray tone, HP -> ours (share of the area inked): " + " ".join(tone))
    dots.append("p%d %.1f%% same, darkness diff %.3f/%.3f" % (i, 100 * agree, bd.mean(), bd.max() if bd.size else 0))
if len(hp_imgs) != len(us_imgs):
    problems.append("decoded page images: HP %d, ours %d" % (len(hp_imgs), len(us_imgs)))

verdict = "settings match" if not problems else "; ".join(problems)
print("%s | %s" % (verdict, " | ".join(dots) if dots else "no images"))
print("\n".join(out))
