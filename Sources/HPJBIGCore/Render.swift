// SPDX-License-Identifier: Apache-2.0

// One CUPS raster page to a whole sheet of 1-bit dots at 1200x600, ready
// for foo2zjs or foo2xqx.  Only the printable area is halftoned; the
// margins are left white, since the printer can't print there.

import Foundation

public struct RenderedPage {
    public var paper: Paper
    public var paperExact: Bool
    public var width: Int             // the whole sheet, in 1200 dpi dots
    public var height: Int            // in 600 dpi lines
    public var bitmap: [UInt8]        // (width + 7) / 8 bytes per row, 1 = black
    public var rasterOrigin: (Int, Int)
}

/// `readRow` must return the next raster line (`bytesPerLine` bytes) or nil
/// at the end of the data.  `canceled` is polled once per output line.
public func renderPage(_ h: RasterPageInfo, settings: JobSettings, margins table: MarginTable,
                       pageNumber: Int, readRow: () -> [UInt8]?,
                       canceled: () -> Bool = { false }) throws -> RenderedPage? {
    let inW = h.width, inH = h.height, inXres = h.xres, inYres = h.yres
    let wPt = h.pageWidthPt, hPt = h.pageHeightPt
    if inW == 0 || inH == 0 || inXres == 0 || inYres == 0 { throw FilterError.badHeader }

    let (paper, exact) = findPaper(name: h.pageSizeName, widthPt: wPt, heightPt: hPt)
    guard let m = table.margins(settings.language, paperCode: paper.code) else {
        throw FilterError.noMargins(paper.name)
    }

    // The whole sheet on the output grid.  Most RIPs send a raster that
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

    // The printable area, starting at the byte that holds its left edge,
    // rounded up to whole bytes.
    let left = m.ulx & ~7
    let top = m.uly
    let printW = fullW - m.ulx - m.lrx
    let printH = fullH - m.uly - m.lry
    if printW < 128 || printH < 64 { throw FilterError.pageTooSmall(printW, printH) }
    let fillW = (printW + 7) & ~7

    let bpl = (fullW + 7) / 8
    var bitmap = [UInt8](repeating: 0, count: fullH * bpl)
    var inkIn = [UInt8](repeating: 0, count: inW + 1)   // [inW] = white
    var inkOut = [UInt8](repeating: 0, count: fillW)

    // Output column -> input column, nearest neighbour.
    var xmap = [Int](repeating: 0, count: fillW)
    for x in 0..<fillW {
        var ix = Int(Double(x + left) * Double(inXres) / Double(outputXRes)) - offX
        if offX == 0 && offY == 0 && ix >= inW { ix = inW - 1 }   // clamp rounding
        xmap[x] = (ix < 0 || ix >= inW) ? inW : ix
    }

    var halftone: HalftoneTable? = nil
    if settings.halftone == .hp && !settings.halftoneName.isEmpty {
        halftone = HalftoneTable.named(settings.halftoneName)
        if halftone == nil {
            FileHandle.standardError.write(Data(
                "WARNING: Unknown halftone \"\(settings.halftoneName)\"; using diffusion\n".utf8))
        }
    }
    var d = Ditherer(width: fillW, threshold: settings.halftone == .threshold,
                     table: halftone, ulx: left, uly: top)
    var inY = 0
    var haveRow = false
    var curSrc = -1
    var row: [UInt8] = []
    var y = 0
    while y < printH && !canceled() {
        var src = Int(Double(y + top) * Double(inYres) / Double(outputYRes)) - offY
        var blank = false
        if src < 0 {
            blank = true
            src = -1
        } else if src >= inH {
            if offX != 0 || offY != 0 { blank = true }
            src = inH - 1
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
        d.ditherRow(inkOut, into: &bitmap, at: (y + top) * bpl + left / 8)
        y += 1
    }
    while inY < inH && !canceled() {
        guard let r = readRow(), r.count >= h.bytesPerLine else {
            throw FilterError.shortRaster(page: pageNumber)
        }
        _ = r
        inY += 1
    }
    if canceled() { return nil }
    return RenderedPage(paper: paper, paperExact: exact, width: fullW, height: fullH,
                        bitmap: bitmap, rasterOrigin: (offX, offY))
}
