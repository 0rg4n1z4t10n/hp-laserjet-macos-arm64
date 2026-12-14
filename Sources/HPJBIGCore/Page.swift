// Paper sizes, job options, raster-to-ink conversion, halftoning and page
// geometry.  This is a line-for-line port of the matching parts of
// src/rastertohpjbig.c; the C filter is the reference and the CI compares
// the two byte for byte.

import Foundation

// MARK: paper sizes

public struct Paper {
    public let name: String       // PPD PageSize name
    public let widthPt: Double
    public let heightPt: Double
    public let code: Int          // DMPAPER code
    public let zjsClip: (Int, Int, Int, Int)   // ulx uly lrx lry
    public let xqxClip: (Int, Int, Int, Int)
}

/// Codes and unprintable margins (in 1200x600 output pixels), taken from
/// foo2zjs-wrapper (-z2) and foo2xqx-wrapper.
public let papers: [Paper] = [
    Paper(name: "Letter", widthPt: 612, heightPt: 792, code: 1, zjsClip: (192, 96, 192, 96), xqxClip: (177, 84, 177, 84)),
    Paper(name: "Legal", widthPt: 612, heightPt: 1008, code: 5, zjsClip: (192, 96, 192, 96), xqxClip: (177, 96, 177, 96)),
    Paper(name: "Executive", widthPt: 522, heightPt: 756, code: 7, zjsClip: (192, 96, 192, 96), xqxClip: (192, 96, 192, 96)),
    Paper(name: "A4", widthPt: 595, heightPt: 842, code: 9, zjsClip: (192, 96, 192, 96), xqxClip: (176, 84, 176, 84)),
    Paper(name: "A5", widthPt: 420, heightPt: 595, code: 11, zjsClip: (192, 96, 192, 96), xqxClip: (192, 96, 192, 96)),
    Paper(name: "B5", widthPt: 516, heightPt: 729, code: 13, zjsClip: (192, 96, 192, 96), xqxClip: (192, 96, 192, 96)),
    Paper(name: "Env10", widthPt: 297, heightPt: 684, code: 20, zjsClip: (192, 96, 192, 96), xqxClip: (171, 78, 171, 78)),
    Paper(name: "EnvDL", widthPt: 312, heightPt: 624, code: 27, zjsClip: (192, 96, 192, 96), xqxClip: (176, 84, 176, 84)),
    Paper(name: "EnvC5", widthPt: 459, heightPt: 649, code: 28, zjsClip: (192, 96, 192, 96), xqxClip: (170, 80, 169, 80)),
    Paper(name: "EnvISOB5", widthPt: 499, heightPt: 709, code: 34, zjsClip: (192, 96, 192, 96), xqxClip: (174, 74, 174, 74)),
    Paper(name: "EnvMonarch", widthPt: 279, heightPt: 540, code: 37, zjsClip: (192, 96, 192, 96), xqxClip: (174, 78, 173, 78)),
]

/// Finds the paper by its PPD name, else the nearest standard size.
/// `exact` is false when the size was not close to a standard one.
public func findPaper(name: String?, widthPt: Double, heightPt: Double) -> (paper: Paper, exact: Bool) {
    if let name = name, !name.isEmpty {
        let lower = name.lowercased()
        if let p = papers.first(where: { $0.name.lowercased() == lower }) {
            return (p, true)
        }
    }
    var best = papers[0]
    var bestd = 1e9
    for p in papers {
        let d = abs(p.widthPt - widthPt) + abs(p.heightPt - heightPt)
        if d < bestd {
            bestd = d
            best = p
        }
    }
    return (best, bestd <= 6)
}

// MARK: options

func isTrue(_ v: String?) -> Bool {
    guard let v = v else { return false }
    let l = v.lowercased()
    return l == "true" || l == "on" || l == "yes" || v == "1"
}

/// C atoi(): optional leading space and sign, then digits; 0 when none.
func atoi(_ s: String) -> Int {
    var it = Substring(s).drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
    var neg = false
    if let c = it.first, c == "-" || c == "+" {
        neg = c == "-"
        it = it.dropFirst()
    }
    var n = 0
    for c in it {
        guard let d = c.wholeNumberValue, c.isASCII else { break }
        n = n &* 10 &+ d
        if n > Int(Int32.max) { break }
    }
    return neg ? -n : n
}

extension JobSettings {
    /// Applies the options the way load_settings() does.
    /// - protocolAttr, firmwareAttr, halftoneAttr: the PPD's
    ///   *hpjbigProtocol, *hpjbigFirmware and *hpjbigHalftone values.
    /// - jobOption: a job option only (cupsGetOption).
    /// - option: a job option, else the PPD's marked choice.
    public mutating func load(protocolAttr: String?, firmwareAttr: String?,
                              halftoneAttr: String? = nil,
                              jobOption: (String) -> String?,
                              option: (String) -> String?) {
        if let a = protocolAttr, let p = PrinterLanguage(name: a) {
            language = p
        }
        if let f = firmwareAttr {
            firmwareName = String(decoding: Array(f.utf8).prefix(63), as: UTF8.self)
        }
        if let t = halftoneAttr {
            halftoneName = String(decoding: Array(t.utf8).prefix(15), as: UTF8.self)
        }
        if let t = jobOption("hpjbig-halftone") {
            halftoneName = String(decoding: Array(t.utf8).prefix(15), as: UTF8.self)
        }
        if let v = jobOption("hpjbig-protocol") {
            switch v.lowercased() {
            case "xqx": language = .xqx
            case "zjs1": language = .zjs1
            default: language = .zjs
            }
        }
        if let v = option("HPDensity") {
            let d = atoi(v)
            if d >= 1 && d <= 5 { density = d }
        }
        economode = isTrue(option("HPEconoMode"))

        if let v = option("MediaType") {
            let table: [(String, Int)] = [
                ("Plain", 1), ("Standard", 1), ("Transparency", 2),
                ("Light", 258), ("Cardstock", 261), ("Heavy", 262),
                ("Rough", 263), ("Labels", 265), ("Envelope", 267),
                ("Vellum", 273), ("Color", 512), ("Letterhead", 513),
                ("Preprinted", 514), ("Prepunched", 515), ("Recycled", 516),
            ]
            let l = v.lowercased()
            for (n, c) in table where n.lowercased() == l { mediaType = c }
        }
        if let v = option("InputSlot") {
            let l = v.lowercased()
            if l == "manual" || l == "manualfeed" { source = 4 }
            else if l == "tray1" || l == "upper" { source = 1 }
            else { source = 7 }
        }
        if let v = option("HPFirmwareDownload") {
            sendFirmware = v.lowercased() != "never"
        }
        if let v = option("HPHalftone") {
            switch v.lowercased() {
            case "threshold": halftone = .threshold
            case "diffusion": halftone = .diffusion
            default: halftone = .hp
            }
        }
    }
}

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

    public var description: String {
        switch self {
        case let .unsupportedRaster(b, c):
            return "Unsupported raster format: \(b) bits per pixel, color space \(c)"
        case .badHeader: return "Bad raster page header"
        case let .pageTooSmall(w, h): return "Page is too small (\(w)x\(h))"
        case let .shortRaster(p): return "Unexpected end of raster data on page \(p)"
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

// MARK: page

public struct RenderedPage {
    public var geometry: PageGeometry
    public var bitmap: [UInt8]        // jbigWidth / 8 bytes per row
    public var paper: Paper
    public var paperExact: Bool
    public var rasterOrigin: (Int, Int)
}

/// Turns one raster page into the printer's 1-bit bitmap.  `readRow` must
/// return the next raster line (`bytesPerLine` bytes) or nil at the end of
/// the data.  `canceled` is polled once per output line.
public func renderPage(_ h: RasterPageInfo, settings: JobSettings, pageNumber: Int,
                       readRow: () -> [UInt8]?, canceled: () -> Bool = { false }) throws -> RenderedPage? {
    let inW = h.width, inH = h.height, inXres = h.xres, inYres = h.yres
    let wPt = h.pageWidthPt, hPt = h.pageHeightPt
    if inW == 0 || inH == 0 || inXres == 0 || inYres == 0 { throw FilterError.badHeader }

    let (paper, exact) = findPaper(name: h.pageSizeName, widthPt: wPt, heightPt: hPt)
    let clip = settings.language.isZjStream ? paper.zjsClip : paper.xqxClip

    // Full page size on the output grid.  Most RIPs send a raster that
    // covers the whole sheet; some send only the imageable area, which is
    // then placed at the ImagingBoundingBox offset with white around it.
    let rwPt = Double(inW) * 72.0 / Double(inXres)
    let rhPt = Double(inH) * 72.0 / Double(inYres)
    var offX = 0, offY = 0
    let fullW: Int, fullH: Int
    if wPt > 0 && hPt > 0 && (rwPt < wPt - 1.0 || rhPt < hPt - 1.0) {
        fullW = Int(wPt * Double(outputXRes) / 72.0 + 0.5)
        fullH = Int(hPt * Double(outputYRes) / 72.0 + 0.5)
        var left = h.imagingBox.0, top = 0.0
        if h.imagingBox.3 > h.imagingBox.1 {
            top = hPt - h.imagingBox.3
        } else {
            left = h.margins.0
            top = hPt - rhPt - h.margins.1
            if top < 0 { top = 0 }
        }
        offX = Int(left * Double(inXres) / 72.0 + 0.5)
        offY = Int(top * Double(inYres) / 72.0 + 0.5)
    } else {
        fullW = Int(Double(inW) * Double(outputXRes) / Double(inXres) + 0.5)
        fullH = Int(Double(inH) * Double(outputYRes) / Double(inYres) + 0.5)
    }

    var ulx = clip.0
    let uly = clip.1
    var lrx = clip.2
    let lry = clip.3
    lrx += ulx & 7      // left clip in whole bytes, as foo2zjs does
    ulx &= ~7

    let realW = fullW - ulx - lrx
    let height = fullH - uly - lry
    if realW < 128 || height < 64 { throw FilterError.pageTooSmall(realW, height) }
    let jbigW = (realW + 127) & ~127
    let geometry = PageGeometry(paperCode: paper.code, width: realW, jbigWidth: jbigW, height: height)

    let bpl = jbigW / 8
    // Like foo2zjs and foo2xqx, fill the last byte of each row completely
    // even when the clipped width is not a multiple of 8.
    let fillW = (realW + 7) & ~7
    var bitmap = [UInt8](repeating: 0, count: height * bpl)
    var inkIn = [UInt8](repeating: 0, count: inW + 1)   // [inW] = white
    var inkOut = [UInt8](repeating: 0, count: fillW)

    // Output column -> input column, nearest neighbour.
    var xmap = [Int](repeating: 0, count: fillW)
    for x in 0..<fillW {
        var ix = Int(Double(x + ulx) * Double(inXres) / Double(outputXRes)) - offX
        if offX == 0 && offY == 0 && ix >= inW { ix = inW - 1 }   // clamp rounding
        xmap[x] = (ix < 0 || ix >= inW) ? inW : ix
    }

    var table: HalftoneTable? = nil
    if settings.halftone == .hp && !settings.halftoneName.isEmpty {
        table = HalftoneTable.named(settings.halftoneName)
        if table == nil {
            FileHandle.standardError.write(Data(
                "WARNING: Unknown halftone \"\(settings.halftoneName)\"; using diffusion\n".utf8))
        }
    }
    var d = Ditherer(width: fillW, threshold: settings.halftone == .threshold,
                     table: table, ulx: ulx, uly: uly)
    var inY = 0
    var haveRow = false
    var curSrc = -1
    var row: [UInt8] = []
    var y = 0
    while y < height && !canceled() {
        var src = Int(Double(y + uly) * Double(inYres) / Double(outputYRes)) - offY
        var blank = false
        if src < 0 {
            blank = true
            src = -1
        } else if src >= inH {
            if offX == 0 && offY == 0 {
                src = inH - 1
            } else {
                blank = true
                src = inH - 1
            }
        }
        while curSrc < src {
            guard let r = readRow(), r.count >= h.bytesPerLine else {
                throw FilterError.shortRaster(page: pageNumber)
            }
            row = r
            inY += 1
            curSrc += 1
            haveRow = false
        }
        if blank {
            for i in 0..<fillW { inkOut[i] = 0 }
        } else {
            if !haveRow {
                try rowToInk(h, row, into: &inkIn)
                inkIn[inW] = 0
                haveRow = true
            }
            for x in 0..<fillW { inkOut[x] = inkIn[xmap[x]] }
        }
        d.ditherRow(inkOut, into: &bitmap, at: y * bpl)
        y += 1
    }
    // Drain the rest of the page's raster data
    while inY < inH && !canceled() {
        guard let r = readRow(), r.count >= h.bytesPerLine else {
            throw FilterError.shortRaster(page: pageNumber)
        }
        _ = r
        inY += 1
    }
    if canceled() { return nil }
    return RenderedPage(geometry: geometry, bitmap: bitmap, paper: paper,
                        paperExact: exact, rasterOrigin: (offX, offY))
}
