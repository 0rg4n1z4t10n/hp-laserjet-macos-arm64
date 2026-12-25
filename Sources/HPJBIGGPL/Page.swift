// SPDX-License-Identifier: GPL-2.0-or-later
// Paper sizes, job options and page geometry, ported line for line from
// src/rastertohpjbig.c; the C filter is the reference and the CI compares
// the two byte for byte.

import Foundation
import HPJBIGCore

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
