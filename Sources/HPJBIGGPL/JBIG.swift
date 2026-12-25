// SPDX-License-Identifier: GPL-2.0-or-later
// JBIG (ITU-T T.82) encoder for one bi-level plane, written for these
// printers: the lowest-resolution layer only, the two-line template,
// typical prediction, 128 lines per stripe and no adaptive template moves.
// That is exactly what foo2zjs and foo2xqx ask JBIG-KIT for
// (jbg_enc_options(ILEAVE|SMID, DELAY_AT|LRLTWO|TPDON|TPBON|DPON, 128, 0, 0)),
// and this port produces the same bytes as JBIG-KIT 2.1 does for it.
//
// Ported from JBIG-KIT's jbig.c and jbig_ar.c, Copyright (C) Markus Kuhn,
// GNU GPL version 2 or later.

/// Probability estimation tables from T.82 Table 24.
private let lszTable: [UInt32] = [
    0x5a1d, 0x2586, 0x1114, 0x080b, 0x03d8, 0x01da, 0x00e5, 0x006f,
    0x0036, 0x001a, 0x000d, 0x0006, 0x0003, 0x0001, 0x5a7f, 0x3f25,
    0x2cf2, 0x207c, 0x17b9, 0x1182, 0x0cef, 0x09a1, 0x072f, 0x055c,
    0x0406, 0x0303, 0x0240, 0x01b1, 0x0144, 0x00f5, 0x00b7, 0x008a,
    0x0068, 0x004e, 0x003b, 0x002c, 0x5ae1, 0x484c, 0x3a0d, 0x2ef1,
    0x261f, 0x1f33, 0x19a8, 0x1518, 0x1177, 0x0e74, 0x0bfb, 0x09f8,
    0x0861, 0x0706, 0x05cd, 0x04de, 0x040f, 0x0363, 0x02d4, 0x025c,
    0x01f8, 0x01a4, 0x0160, 0x0125, 0x00f6, 0x00cb, 0x00ab, 0x008f,
    0x5b12, 0x4d04, 0x412c, 0x37d8, 0x2fe8, 0x293c, 0x2379, 0x1edf,
    0x1aa9, 0x174e, 0x1424, 0x119c, 0x0f6b, 0x0d51, 0x0bb6, 0x0a40,
    0x5832, 0x4d1c, 0x438e, 0x3bdd, 0x34ee, 0x2eae, 0x299a, 0x2516,
    0x5570, 0x4ca9, 0x44d9, 0x3e22, 0x3824, 0x32b4, 0x2e17, 0x56a8,
    0x4f46, 0x47e5, 0x41cf, 0x3c3d, 0x375e, 0x5231, 0x4c0f, 0x4639,
    0x415e, 0x5627, 0x50e7, 0x4b85, 0x5597, 0x504f, 0x5a10, 0x5522,
    0x59eb,
]

private let nmpsTable: [UInt8] = [
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 13, 15, 16,
    17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
    33, 34, 35, 9, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48,
    49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 32,
    65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 48,
    81, 82, 83, 84, 85, 86, 87, 71, 89, 90, 91, 92, 93, 94, 86, 96,
    97, 98, 99, 100, 93, 102, 103, 104, 99, 106, 107, 103, 109, 107, 111, 109,
    111,
]

/// Low 7 bits: next state after an LPS; bit 7: swap the MPS.
private let nlpsTable: [UInt8] = [
    129, 14, 16, 18, 20, 23, 25, 28, 30, 33, 35, 9, 10, 12, 143, 36,
    38, 39, 40, 42, 43, 45, 46, 48, 49, 51, 52, 54, 56, 57, 59, 60,
    62, 63, 32, 33, 165, 64, 65, 67, 68, 69, 70, 72, 73, 74, 75, 77,
    78, 79, 48, 50, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 61, 61,
    193, 80, 81, 82, 83, 84, 86, 87, 87, 72, 72, 74, 74, 75, 77, 77,
    208, 88, 89, 90, 91, 92, 93, 86, 216, 95, 96, 97, 99, 99, 93, 223,
    101, 102, 103, 104, 99, 105, 106, 107, 103, 233, 108, 109, 110, 111, 238, 112,
    240,
]

private let markerStuff: UInt8 = 0x00
private let markerEsc: UInt8 = 0xff
private let markerSDNorm: UInt8 = 0x02

/// The QM arithmetic coder of T.82 (JBIG-KIT's arith_encode).
struct ArithmeticEncoder {
    var st = [UInt8](repeating: 0, count: 4096)
    private var c: UInt64 = 0
    private var a: UInt64 = 0x10000
    private var sc = 0
    private var ct = 11
    private var buffer = -1
    var out: [UInt8] = []

    mutating func start(keepStatistics: Bool) {
        if !keepStatistics {
            for i in st.indices { st[i] = 0 }
        }
        c = 0
        a = 0x10000
        sc = 0
        ct = 11
        buffer = -1
        out.removeAll(keepingCapacity: true)
    }

    private mutating func put(_ b: Int) {
        out.append(UInt8(truncatingIfNeeded: b))
    }

    mutating func encode(_ cx: Int, _ pix: Int) {
        let s = st[cx]
        let ss = Int(s & 0x7f)
        let lsz = UInt64(lszTable[ss])

        if ((pix << 7) ^ Int(s)) & 0x80 != 0 {
            // less probable symbol
            a -= lsz
            if a >= lsz {
                c += a
                a = lsz
            }
            st[cx] = (s & 0x80) ^ nlpsTable[ss]
        } else {
            // more probable symbol
            a -= lsz
            if a & 0xffff_8000 != 0 { return }
            if a < lsz {
                c += a
                a = lsz
            }
            st[cx] = (s & 0x80) | nmpsTable[ss]
        }

        // renormalisation
        repeat {
            a <<= 1
            c <<= 1
            ct -= 1
            if ct == 0 {
                let temp = Int(c >> 19)
                if temp & ~0xff != 0 {
                    // carry into the buffered bytes
                    if buffer >= 0 {
                        buffer += 1
                        put(buffer)
                        if buffer == Int(markerEsc) { put(Int(markerStuff)) }
                    }
                    while sc > 0 { put(0x00); sc -= 1 }
                    buffer = temp & 0xff
                } else if temp == 0xff {
                    sc += 1
                } else {
                    if buffer >= 0 { put(buffer) }
                    while sc > 0 { put(0xff); put(Int(markerStuff)); sc -= 1 }
                    buffer = temp
                }
                c &= 0x7ffff
                ct = 8
            }
        } while a < 0x8000
    }

    mutating func flush() {
        let temp = (a &- 1 &+ c) & 0xffff_0000
        if temp < c {
            c = temp + 0x8000
        } else {
            c = temp
        }
        c <<= UInt64(ct)
        if c & 0xf800_0000 != 0 {
            if buffer >= 0 {
                put(buffer + 1)
                if buffer + 1 == Int(markerEsc) { put(Int(markerStuff)) }
            }
            if c & 0x7ff_f800 != 0 {
                while sc > 0 { put(0x00); sc -= 1 }
            }
        } else {
            if buffer >= 0 { put(buffer) }
            while sc > 0 { put(0xff); put(Int(markerStuff)); sc -= 1 }
        }
        if c & 0x7ff_f800 != 0 {
            let b1 = Int((c >> 19) & 0xff)
            put(b1)
            if b1 == Int(markerEsc) { put(Int(markerStuff)) }
            if c & 0x7_f800 != 0 {
                let b2 = Int((c >> 11) & 0xff)
                put(b2)
                if b2 == Int(markerEsc) { put(Int(markerStuff)) }
            }
        }
    }
}

public enum JBIG {
    /// Context of the typical-prediction pseudo pixel (two-line template).
    private static let tpb2cx = 0x195

    /// Encodes a packed bitmap (rows of `(width + 7) / 8` bytes, MSB first,
    /// 1 = black).  Returns the 20-byte header (BIH) and the stripe data.
    /// The last byte of each row is cleared past `width`, as JBIG-KIT does.
    public static func encode(bitmap: inout [UInt8], width: Int, height: Int,
                              linesPerStripe l0: Int = 128) -> (bih: [UInt8], data: [UInt8]) {
        precondition(width > 0 && height > 0 && l0 > 0)
        let bpl = (width + 7) / 8
        precondition(bitmap.count >= bpl * height)
        if width & 7 != 0 {
            let mask = ~UInt8((1 << (8 - (width & 7))) - 1)
            for y in 0..<height { bitmap[y * bpl + bpl - 1] &= mask }
        }

        let options = 0x40 | 0x10 | 0x08 | 0x04   // LRLTWO TPDON TPBON DPON
        var bih = [UInt8](repeating: 0, count: 20)
        bih[2] = 1                                // planes
        for (i, v) in [width, height, l0].enumerated() {
            bih[4 + 4 * i] = UInt8(truncatingIfNeeded: v >> 24)
            bih[5 + 4 * i] = UInt8(truncatingIfNeeded: v >> 16)
            bih[6 + 4 * i] = UInt8(truncatingIfNeeded: v >> 8)
            bih[7 + 4 * i] = UInt8(truncatingIfNeeded: v)
        }
        bih[16] = 0                               // MX
        bih[17] = 0                               // MY
        bih[18] = 0x02 | 0x01                     // ILEAVE | SMID
        bih[19] = UInt8(options & 0x7f)

        var data: [UInt8] = []
        data.reserveCapacity(bitmap.count / 8)
        var coder = ArithmeticEncoder()
        let stripes = (height + l0 - 1) / l0

        for stripe in 0..<stripes {
            let reset = stripe == 0
            coder.start(keepStatistics: !reset)
            var y = stripe * l0

            // typical prediction state carried over from the previous stripe
            var ltpOld = false
            if !reset {
                ltpOld = true
                let p = (y - 1) * bpl
                if y > 1 {
                    let q = p - bpl
                    for k in 0..<bpl where bitmap[p + k] != bitmap[q + k] { ltpOld = false; break }
                } else {
                    for k in 0..<bpl where bitmap[p + k] != 0 { ltpOld = false; break }
                }
            }

            var i = 0
            while i < l0 && y < height {
                let row = y * bpl
                let havePrev = i > 0 || !reset

                // typical prediction: is this line the same as the one above?
                var ltp = true
                if havePrev {
                    let q = row - bpl
                    for k in 0..<bpl where bitmap[row + k] != bitmap[q + k] { ltp = false; break }
                } else {
                    for k in 0..<bpl where bitmap[row + k] != 0 { ltp = false; break }
                }
                coder.encode(tpb2cx, ltp == ltpOld ? 1 : 0)
                ltpOld = ltp
                if ltp {
                    i += 1
                    y += 1
                    continue
                }

                // two-line template: line_h2 holds the line above
                var lineH1: UInt64 = 0
                var lineH2: UInt64 = havePrev ? UInt64(bitmap[row - bpl]) << 8 : 0
                var j = 0
                var k = 0
                while j < width {
                    lineH1 |= UInt64(bitmap[row + k])
                    if j < bpl * 8 - 8 && havePrev {
                        lineH2 |= UInt64(bitmap[row - bpl + k + 1])
                    }
                    repeat {
                        lineH1 = lineH1 &<< 1
                        lineH2 = lineH2 &<< 1
                        let cx = Int(((lineH2 >> 10) & 0x3f0) | ((lineH1 >> 9) & 0x00f))
                        coder.encode(cx, Int((lineH1 >> 8) & 1))
                        j += 1
                    } while j & 7 != 0 && j < width
                    k += 1
                }
                i += 1
                y += 1
            }

            coder.flush()
            // drop trailing zero bytes, but keep a stuffed 0xff 0x00 intact
            var sde = coder.out
            while let last = sde.last, last == 0 { sde.removeLast() }
            if let last = sde.last, last == markerEsc { sde.append(markerStuff) }
            data.append(contentsOf: sde)
            data.append(markerEsc)
            data.append(markerSDNorm)
        }
        return (bih, data)
    }
}
