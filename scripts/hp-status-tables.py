#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Prints the status tables of HP's rastertozjs filter (P1100/P1560/P1600 and
# M1130/M1210 families): which PJL status codes it reported, under which
# message key, and which CUPS printer-state-reason each key set.  Run in CI
# by scripts/inventory-hp-package.sh on HP's own file; nothing of HP's is
# kept.  Only reads the file named on the command line.
#
# Usage: hp-status-tables.py PROGRAM
#
# Copyright (C) 2026 hpjbig contributors.

import struct
import sys

CPU_X86_64 = 0x01000007
CPU_I386 = 7


def thin_slices(data):
    """(cputype, offset) of each architecture in a fat or thin Mach-O."""
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic == 0xCAFEBABE:
        n = struct.unpack_from(">I", data, 4)[0]
        out = []
        for i in range(n):
            cpu, _sub, off, _size, _align = struct.unpack_from(">iiIII", data, 8 + 20 * i)
            out.append((cpu, off))
        return out
    cpu = struct.unpack_from("<i", data, 4)[0]
    return [(cpu, 0)]


class MachO:
    def __init__(self, data, base):
        self.d, self.base = data, base
        magic = struct.unpack_from("<I", data, base)[0]
        self.is64 = magic == 0xFEEDFACF
        if magic not in (0xFEEDFACF, 0xFEEDFACE):
            raise ValueError("not a little-endian Mach-O")
        ncmds = struct.unpack_from("<I", data, base + 16)[0]
        off = base + (32 if self.is64 else 28)
        self.segments = []      # (vmaddr, vmsize, fileoff, filesize)
        self.symbols = {}
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", data, off)
            if cmd == 0x19:     # LC_SEGMENT_64
                vm, vms, fo, fs = struct.unpack_from("<QQQQ", data, off + 24)
                self.segments.append((vm, vms, fo, fs))
            elif cmd == 0x1:    # LC_SEGMENT
                vm, vms, fo, fs = struct.unpack_from("<IIII", data, off + 24)
                self.segments.append((vm, vms, fo, fs))
            elif cmd == 0x2:    # LC_SYMTAB
                symoff, nsyms, stroff, _ = struct.unpack_from("<IIII", data, off + 8)
                esz = 16 if self.is64 else 12
                for i in range(nsyms):
                    e = base + symoff + esz * i
                    strx, typ = struct.unpack_from("<IB", data, e)
                    val = struct.unpack_from("<Q" if self.is64 else "<I", data, e + 8)[0]
                    if typ & 0xE0:      # debugging entries
                        continue
                    name = self.cstr_at(base + stroff + strx)
                    if name and val:
                        self.symbols.setdefault(name, val)
            off += size

    def cstr_at(self, pos):
        end = self.d.find(b"\0", pos)
        return self.d[pos:end].decode("latin-1") if end >= 0 else ""

    def file_offset(self, vm):
        for svm, svms, fo, fs in self.segments:
            if svm <= vm < svm + min(svms, fs or svms) and fs:
                return self.base + fo + (vm - svm)
        return None

    def ptr(self, pos):
        return struct.unpack_from("<Q" if self.is64 else "<I", self.d, pos)[0]

    def string(self, vm):
        if not vm:
            return None
        pos = self.file_offset(vm)
        return None if pos is None else self.cstr_at(pos)


def main():
    data = open(sys.argv[1], "rb").read()
    slices = dict(thin_slices(data))
    cpu = CPU_X86_64 if CPU_X86_64 in slices else (CPU_I386 if CPU_I386 in slices else None)
    if cpu is None:
        print("no x86_64 or i386 code")
        return
    m = MachO(data, slices[cpu])
    ps = 8 if m.is64 else 4
    tables = sorted(n for n in m.symbols if "Table" in n)
    print("tables:", " ".join(tables) or "(none)")

    st = next((n for n in tables if n.endswith("StatusTable")), None)
    if st:
        pos = m.file_offset(m.symbols[st])
        esz = 8 + 2 * ps
        print("StatusTable: code range | message key | second field")
        for i in range(400):
            e = pos + esz * i
            lo, hi = struct.unpack_from("<ii", m.d, e)
            p1, p2 = m.ptr(e + 8), m.ptr(e + 8 + ps)
            if lo == 0:
                break
            rng = str(lo) if hi == 0 else "%d-%d" % (lo, hi)
            s1 = m.string(p1)
            print("  %-12s %-28s %s" % (rng, m.string(p2), repr(s1) if s1 is not None else hex(p1)))

    sm = next((n for n in tables if n.endswith("StateMsgTable")), None)
    if sm:
        pos = m.file_offset(m.symbols[sm])
        print("StateMsgTable: message key -> printer-state-reason (+ \"-error\")")
        for i in range(200):
            e = pos + 2 * ps * i
            k, v = m.ptr(e), m.ptr(e + ps)
            if v == 0:
                break
            print("  %-28s %s" % (m.string(k), m.string(v)))


if __name__ == "__main__":
    main()
