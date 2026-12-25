#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Prints chosen Objective-C methods of one of HP's programs from its otool
# disassembly, with the constant strings (@"...") they use written out,
# which otool can't do for these programs.  Run in CI by
# scripts/inventory-hp-package.sh to see how HP's P1005 filters turned
# printer status codes into printer states; nothing of HP's is kept.
#
# Usage: hp-objc-methods.py PROGRAM OTOOL-oV.txt OTOOL-tvV.txt METHOD...
#
# Copyright (C) 2026 hpjbig contributors.

import re
import struct
import sys

sys.path.insert(0, __import__("os").path.dirname(__file__))
from importlib import import_module  # noqa: E402

tables = import_module("hp-status-tables")


def main():
    prog, objc_txt, dis_txt, *methods = sys.argv[1:]
    data = open(prog, "rb").read()
    slices = dict(tables.thin_slices(data))
    if tables.CPU_X86_64 not in slices:
        print("no x86_64 code")
        return
    m = tables.MachO(data, slices[tables.CPU_X86_64])

    # Every method's name and start, from otool -oV.
    imps, name = [], None
    for line in open(objc_txt, errors="replace"):
        f = line.split()
        if len(f) >= 3 and f[0] == "name":
            name = f[-1]
        elif len(f) >= 2 and f[0] == "imp":
            a = int(f[1], 16)
            if a:
                imps.append((a, name))
    starts = sorted({a for a, _ in imps})

    # The disassembly: address -> (text), in order.
    lines = []
    for line in open(dis_txt, errors="replace"):
        mm = re.match(r"^([0-9a-f]{8,16})\s+(.*)$", line.rstrip("\n"))
        if mm:
            lines.append((int(mm.group(1), 16), mm.group(2)))
    index = {a: i for i, (a, _) in enumerate(lines)}

    def cfstring(addr):
        pos = m.file_offset(addr)
        if pos is None:
            return None
        _isa, flags, sptr, length = struct.unpack_from("<QQQQ", m.d, pos)
        for cand in (sptr, sptr & 0xFFFFFFFFF, (sptr & 0xFFFFFFFF) + 0x100000000):
            p = m.file_offset(cand)
            if p is None or length > 4096:
                continue
            raw = m.d[p:p + (length * 2 if flags & 0xFF == 0xD0 else length)]
            try:
                return raw.decode("utf-16-le") if flags & 0xFF == 0xD0 else raw.decode("latin-1")
            except UnicodeDecodeError:
                continue
        return None

    for want in methods:
        for a, n in imps:
            if n != want or a not in index:
                continue
            nxt = next((s for s in starts if s > a), None)
            print("   %s at 0x%x" % (n, a))
            i = index[a]
            count = 0
            while i < len(lines) and (nxt is None or lines[i][0] < nxt) and count < 600:
                addr, text = lines[i]
                extra = ""
                r = re.search(r"leaq\s+(-?0x[0-9a-f]+)\(%rip\)", text)
                if r and "cfstring" in text and i + 1 < len(lines):
                    target = lines[i + 1][0] + int(r.group(1), 16)
                    s = cfstring(target)
                    if s is not None:
                        extra = "   => @%r" % s
                print("      %x  %s%s" % (addr, text, extra))
                i += 1
                count += 1


if __name__ == "__main__":
    main()
