#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Write a gray-level probe page as a CUPS raster.

Usage: make-probe-raster.py IN.ras OUT.ras LAYOUT.json

IN.ras is any raster made with the printer file in question (for example by
cupsfilter); its first page header is kept, so the probe page has exactly the
size, resolution and color space that the printer's driver expects.  Its
pixels are replaced by a 16x16 grid of flat patches, one for each ink level
0..255, inside a solid black frame.  LAYOUT.json records where the frame and
the patches are, in raster pixels, for tests/halftone-probe.py.

Only uncompressed 8-bit gray rasters (sync RaS3 or RaSt) are handled.
"""
import json
import struct
import sys

src, dst, layout_path = sys.argv[1:4]
data = open(src, "rb").read()
sync = data[:4]
if sync in (b"RaS3", b"RaSt", b"RaS2"):
    end = ">"
elif sync in (b"3SaR", b"tSaR", b"2SaR"):
    end = "<"
else:
    sys.exit("not a CUPS raster: %r" % sync)
if sync in (b"RaS2", b"2SaR"):
    sys.exit("compressed (v2) raster is not handled")


def u32(off):
    return struct.unpack(end + "I", data[4 + off:8 + off])[0]


width, height = u32(372), u32(376)
bpc, bpp, bpl, cs = u32(384), u32(388), u32(392), u32(400)
xres, yres = u32(276), u32(280)
page_w, page_h = u32(352), u32(356)                   # points
ibb = [u32(284 + 4 * i) for i in range(4)]            # points
margins = [u32(312), u32(316)]
# Where the raster's top left corner is on the sheet, in raster pixels, as
# rastertohpjbig works it out: a raster smaller than the sheet covers the
# imageable area.
off_x = off_y = 0
rw, rh = width * 72.0 / xres, height * 72.0 / yres
if page_w > 0 and page_h > 0 and (rw < page_w - 1.0 or rh < page_h - 1.0):
    if ibb[3] > ibb[1]:
        left, top = ibb[0], page_h - ibb[3]
    else:
        left, top = margins[0], max(page_h - rh - margins[1], 0)
    off_x, off_y = int(left * xres / 72.0 + 0.5), int(top * yres / 72.0 + 0.5)
if bpp != 8 or bpc != 8:
    sys.exit("probe needs an 8-bit gray raster, got %d bits per pixel" % bpp)
# Header size: v3 has the full 1796-byte header; v1 has 420 bytes.
hdr = 1796 if len(data) >= 4 + 1796 + bpl * height else 420
header = data[4:4 + hdr]

# In CUPS_CSPACE_W (0) and CUPS_CSPACE_SW (18) 255 is white; in
# CUPS_CSPACE_K (3) 255 is full ink.
white_is_255 = cs in (0, 18)


def byte_for_ink(k):
    return 255 - k if white_is_255 else k


margin, frame = 200, 24
inner_w = width - 2 * margin - 2 * frame
inner_h = height - 2 * margin - 2 * frame
pw, ph = inner_w // 16, inner_h // 16
gx0, gy0 = margin + frame, margin + frame

row_white = bytes([byte_for_ink(0)]) * width
out = bytearray(row_white * height)
black = byte_for_ink(255)


def fill(x0, y0, x1, y1, val):
    for y in range(y0, y1):
        o = y * width
        out[o + x0:o + x1] = bytes([val]) * (x1 - x0)


# Frame: the outer edge is at (margin, margin).
fx0, fy0 = margin, margin
fx1, fy1 = gx0 + 16 * pw + frame, gy0 + 16 * ph + frame
fill(fx0, fy0, fx1, fy0 + frame, black)
fill(fx0, fy1 - frame, fx1, fy1, black)
fill(fx0, fy0, fx0 + frame, fy1, black)
fill(fx1 - frame, fy0, fx1, fy1, black)
patches = []
for k in range(256):
    r, c = divmod(k, 16)
    x0, y0 = gx0 + c * pw, gy0 + r * ph
    fill(x0, y0, x0 + pw, y0 + ph, byte_for_ink(k))
    patches.append([k, x0, y0, pw, ph])

with open(dst, "wb") as f:
    f.write(sync)
    f.write(header)
    for y in range(height):
        f.write(out[y * width:(y + 1) * width])
        if bpl > width:
            f.write(bytes([byte_for_ink(0)]) * (bpl - width))
json.dump({"width": width, "height": height, "xres": xres, "yres": yres,
           "colorspace": cs, "frame": [fx0, fy0, fx1, fy1],
           "page_pt": [page_w, page_h], "raster_on_page": [off_x, off_y],
           "patches": patches}, open(layout_path, "w"))
print("probe raster %dx%d at %dx%d dpi, color space %d, patches %dx%d, "
      "raster at %d,%d on the sheet" % (width, height, xres, yres, cs, pw, ph, off_x, off_y))
