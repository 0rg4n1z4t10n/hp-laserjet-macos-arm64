// SPDX-License-Identifier: Apache-2.0

// CUPS raster rows to ink, and halftoning to the printer's 1-bit grid.

import Foundation

// MARK: raster input

/// The fields of a CUPS raster page header that the filter uses.
public struct RasterPageInfo {
    public var width: Int              // cupsWidth
    public var height: Int             // cupsHeight
    public var xres: Int               // HWResolution
    public var yres: Int
    public var bytesPerLine: Int
    public var bitsPerPixel: Int
    public var bitsPerColor: Int
    public var colorSpace: Int         // cups_cspace_t
    public var pageWidthPt: Double     // PageSize
    public var pageHeightPt: Double
    public var imagingBox: (Double, Double, Double, Double)   // ImagingBoundingBox
    public var margins: (Double, Double)
    public var pageSizeName: String?   // cupsPageSizeName

    public init(width: Int, height: Int, xres: Int, yres: Int, bytesPerLine: Int,
                bitsPerPixel: Int, bitsPerColor: Int, colorSpace: Int,
                pageWidthPt: Double, pageHeightPt: Double,
                imagingBox: (Double, Double, Double, Double), margins: (Double, Double),
                pageSizeName: String?) {
        self.width = width; self.height = height; self.xres = xres; self.yres = yres
        self.bytesPerLine = bytesPerLine; self.bitsPerPixel = bitsPerPixel
        self.bitsPerColor = bitsPerColor; self.colorSpace = colorSpace
        self.pageWidthPt = pageWidthPt; self.pageHeightPt = pageHeightPt
        self.imagingBox = imagingBox; self.margins = margins
        self.pageSizeName = pageSizeName
    }
}

public enum ColorSpace {
    public static let w = 0, rgb = 1, k = 3, cmyk = 6, kcmy = 8
    public static let rgbw = 17, sw = 18, srgb = 19, adobeRGB = 20
}

public enum FilterError: Error, CustomStringConvertible {
    case unsupportedRaster(bitsPerPixel: Int, colorSpace: Int)
    case badHeader
    case pageTooSmall(Int, Int)
    case shortRaster(page: Int)
    case noMargins(String)

    public var description: String {
        switch self {
        case let .unsupportedRaster(b, c):
            return "Unsupported raster format: \(b) bits per pixel, color space \(c)"
        case .badHeader: return "Bad raster page header"
        case let .pageTooSmall(w, h): return "Page is too small (\(w)x\(h))"
        case let .shortRaster(p): return "Unexpected end of raster data on page \(p)"
        case let .noMargins(n): return "No margins known for paper \(n)"
        }
    }
}

/// Converts one raster row to ink, 0 = white ... 255 = full black, one
/// value per input pixel.
public func rowToInk(_ h: RasterPageInfo, _ row: [UInt8], into ink: inout [UInt8]) throws {
    let w = h.width
    let cs = h.colorSpace
    let additive = cs == ColorSpace.w || cs == ColorSpace.sw || cs == ColorSpace.rgb ||
        cs == ColorSpace.srgb || cs == ColorSpace.adobeRGB || cs == ColorSpace.rgbw

    switch h.bitsPerPixel {
    case 1:
        // for W, 1 = white; for K, 1 = black
        for x in 0..<w {
            let bit = (row[x >> 3] >> (7 - UInt8(x & 7))) & 1
            let black = additive ? bit == 0 : bit == 1
            ink[x] = black ? 255 : 0
        }
    case 8:
        for x in 0..<w { ink[x] = additive ? 255 - row[x] : row[x] }
    case 16 where h.bitsPerColor == 16:
        for x in 0..<w {
            let v = row[2 * x]   // big-endian high byte
            ink[x] = additive ? 255 - v : v
        }
    case 24, 32:
        let step = h.bitsPerPixel / 8
        for x in 0..<w {
            let o = x * step
            if cs == ColorSpace.cmyk || cs == ColorSpace.kcmy {
                let isCMYK = cs == ColorSpace.cmyk
                let k = Int(isCMYK ? row[o + 3] : row[o])
                let c = Int(isCMYK ? row[o] : row[o + 1])
                let m = Int(isCMYK ? row[o + 1] : row[o + 2])
                let y = Int(isCMYK ? row[o + 2] : row[o + 3])
                let v = k + (30 * c + 59 * m + 11 * y) / 100
                ink[x] = UInt8(min(v, 255))
            } else {
                let lum = (30 * Int(row[o]) + 59 * Int(row[o + 1]) + 11 * Int(row[o + 2])) / 100
                ink[x] = UInt8(255 - lum)
            }
        }
    default:
        throw FilterError.unsupportedRaster(bitsPerPixel: h.bitsPerPixel, colorSpace: cs)
    }
}

// MARK: halftoning

/// By default HP's own ordered dither for the model (tables measured from
/// HP's filters, see data/hp-halftone.txt), laid on the sheet from its
/// corner; otherwise serpentine Floyd-Steinberg on the 1200x600 output
/// grid, or a plain threshold.  Pure black and white input stays exact, so
/// text and lines remain crisp.
public struct Ditherer {
    let width: Int
    let threshold: Bool
    let table: HalftoneTable?
    let ulx: Int, uly: Int  // sheet position of the image's corner (dots)
    var errCur: [Int]       // width + 2 entries; index x + 1 is column x
    var errNext: [Int]
    var row = 0

    public init(width: Int, threshold: Bool, table: HalftoneTable? = nil, ulx: Int = 0, uly: Int = 0) {
        self.width = width
        self.threshold = threshold
        self.table = table
        self.ulx = ulx
        self.uly = uly
        errCur = [Int](repeating: 0, count: width + 2)
        errNext = errCur
    }

    /// HP's ordered dither.  Each 600 dpi cell (2 dots, ulx is even) gets a
    /// 2-bit value, the number of its thresholds at or below the cell's ink;
    /// the left dot is the high bit.  A cell whose two dots are both pure
    /// black or white keeps them as they are.
    mutating func ditherRowHP(_ t: HalftoneTable, _ ink: [UInt8], into out: inout [UInt8], at offset: Int) {
        let rowBase = ((row + uly) % t.height) * t.width * 3
        var cell = (ulx / 2) % t.width
        var x = 0
        while x + 1 < width {
            let a = Int(ink[x]), b = Int(ink[x + 1])
            let left: Bool, right: Bool
            if (a == 0 || a == 255) && (b == 0 || b == 255) {
                left = a == 255
                right = b == 255
            } else {
                let m = (a + b + 1) >> 1
                let i = rowBase + cell * 3
                var v = 0
                if m >= Int(t.thresholds[i]) { v += 1 }
                if m >= Int(t.thresholds[i + 1]) { v += 1 }
                if m >= Int(t.thresholds[i + 2]) { v += 1 }
                left = (v >> 1) != 0
                right = (v & 1) != 0
            }
            if left { out[offset + (x >> 3)] |= UInt8(0x80 >> (x & 7)) }
            if right { out[offset + ((x + 1) >> 3)] |= UInt8(0x80 >> ((x + 1) & 7)) }
            cell += 1
            if cell == t.width { cell = 0 }
            x += 2
        }
        row += 1
    }

    /// `ink` has `width` entries; sets bits in `out` starting at byte
    /// `offset` (packed, MSB first, 1 = black).
    public mutating func ditherRow(_ ink: [UInt8], into out: inout [UInt8], at offset: Int) {
        if let t = table {
            ditherRowHP(t, ink, into: &out, at: offset)
            return
        }
        let w = width
        let dir = (row & 1) != 0 ? -1 : 1
        for i in 0..<errNext.count { errNext[i] = 0 }
        for i in 0..<w {
            let x = dir > 0 ? i : w - 1 - i
            let v = Int(ink[x])
            let on: Bool
            if threshold || v == 0 || v == 255 {
                on = v >= 128
            } else {
                let val = v + errCur[x + 1] / 16
                on = val >= 128
                let e = val - (on ? 255 : 0)
                errCur[x + dir + 1] += e * 7
                errNext[x - dir + 1] += e * 3
                errNext[x + 1] += e * 5
                errNext[x + dir + 1] += e * 1
            }
            if on {
                out[offset + (x >> 3)] |= UInt8(0x80 >> (x & 7))
            }
        }
        swap(&errCur, &errNext)
        row += 1
    }
}
