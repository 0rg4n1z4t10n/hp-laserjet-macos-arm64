// The printers' stream formats: ZjStream (foo2zjs -z2 and -z1) and XQX
// (foo2xqx), with the PJL job header they expect.  The layout follows
// foo2zjs.c and foo2xqx.c by Rick Richardson (GNU GPL version 2 or later)
// and matches the C filter, src/rastertohpjbig.c, byte for byte.

public enum PrinterLanguage: Int {
    case zjs = 1        // ZjStream, foo2zjs -z2: P1100, P1560, P1600 series
    case xqx = 2        // XQX, foo2xqx: P1005 ... P1009, P1505, M1005, ...
    case zjs1 = 3       // ZjStream, foo2zjs -z1: 1022, M1319f, P2035

    public init?(name: String) {
        switch name.lowercased() {
        case "zjs": self = .zjs
        case "zjs1": self = .zjs1
        case "xqx": self = .xqx
        default: return nil
        }
    }

    public var name: String {
        switch self {
        case .zjs: return "zjs"
        case .zjs1: return "zjs1"
        case .xqx: return "xqx"
        }
    }

    public var isZjStream: Bool { self != .xqx }
}

public struct JobSettings {
    public var language: PrinterLanguage = .zjs
    public var density = 3           // 1...5
    public var economode = false
    public var mediaType = 1         // DMMEDIATYPE
    public var source = 7            // DMDEFAULTSOURCE
    public var sendFirmware = true
    public var firmwareName = ""
    public var halftone = HalftoneMode.hp
    public var halftoneName = ""     // the PPD's *hpjbigHalftone

    public init() {}
}

public enum HalftoneMode {
    case hp             // HP's ordered dither for the model
    case diffusion      // Floyd-Steinberg
    case threshold
}

public struct PageGeometry {
    public var paperCode: Int
    public var width: Int            // image width in 1200 dpi pixels
    public var jbigWidth: Int        // width rounded up to 128
    public var height: Int           // in 600 dpi lines

    public init(paperCode: Int, width: Int, jbigWidth: Int, height: Int) {
        self.paperCode = paperCode
        self.width = width
        self.jbigWidth = jbigWidth
        self.height = height
    }
}

/// Output device resolution: "1200x600" is sent as 600 dpi, 2 bits per pixel.
public let outputXRes = 1200
public let outputYRes = 600

/// Builds the bytes of a print job.  Call `take()` to collect what has been
/// written so far.
public struct StreamWriter {
    public private(set) var bytes: [UInt8] = []
    public let settings: JobSettings

    public init(settings: JobSettings) {
        self.settings = settings
    }

    public mutating func take() -> [UInt8] {
        defer { bytes.removeAll(keepingCapacity: true) }
        return bytes
    }

    // MARK: primitives

    mutating func put(_ s: String) { bytes.append(contentsOf: Array(s.utf8)) }
    mutating func put(_ b: [UInt8]) { bytes.append(contentsOf: b) }
    mutating func put(_ b: ArraySlice<UInt8>) { bytes.append(contentsOf: b) }

    mutating func be32(_ v: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: v >> 24))
        bytes.append(UInt8(truncatingIfNeeded: v >> 16))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v))
    }

    mutating func be16(_ v: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
        bytes.append(UInt8(truncatingIfNeeded: v))
    }

    // ZjStream chunk types and items
    enum ZJT: UInt32 { case startDoc = 0, endDoc, startPage, endPage, jbigBIH, jbigBID, endJBIG }
    enum ZJI: UInt16 {
        case pageCount = 0, dmCollate = 1, dmDuplex = 2, dmPaper = 3, dmCopies = 4
        case dmDefaultSource = 5, dmMediaType = 6, nbie = 7, resolutionX = 8
        case resolutionY = 9, rasterX = 12, rasterY = 13, videoBPP = 16
        case videoX = 17, videoY = 18, ret = 22, economode = 23
    }

    mutating func zjsChunk(_ type: ZJT, rsvd: UInt16, items: UInt32, size: Int) {
        be32(UInt32(16 + size))
        be32(type.rawValue)
        be32(items)
        be16(rsvd)
        put([0x5a, 0x5a])   // "ZZ"
    }

    mutating func zjsItem(_ item: ZJI, _ value: Int) {
        be32(12)
        be16(item.rawValue)
        put([1, 0])         // ZJIT_UINT32
        be32(UInt32(truncatingIfNeeded: value))
    }

    // XQX chunk types and items
    enum XQX: UInt32 { case startDoc = 1, endDoc, startPage, endPage, startPlane, endPlane, jbig }
    enum XQXI {
        static let dmDuplex: UInt32 = 0x1000_0002
        static let copies: UInt32 = 0x2000_0005
        static let dmDefaultSource: UInt32 = 0x2000_0006
        static let dmMediaType: UInt32 = 0x2000_0000
        static let resolutionX: UInt32 = 0x2000_0008
        static let resolutionY: UInt32 = 0x2000_0009
        static let rasterX: UInt32 = 0x2000_000d
        static let rasterY: UInt32 = 0x2000_000e
        static let videoBPP: UInt32 = 0x2000_000a
        static let videoX: UInt32 = 0x2000_000f
        static let videoY: UInt32 = 0x2000_0010
        static let economode: UInt32 = 0x2000_0011
        static let dmPaper: UInt32 = 0x2000_0001
        static let bih: UInt32 = 0x4000_0002
        static let end: UInt32 = 0x8000_0001
    }

    mutating func xqxChunk(_ type: XQX, items: UInt32) {
        be32(type.rawValue)
        be32(items)
    }

    mutating func xqxItem(_ item: UInt32, _ value: Int) {
        be32(item)
        be32(4)
        be32(UInt32(truncatingIfNeeded: value))
    }

    // MARK: document

    /// `dateTime` is "YYYYMMDDhhmmss" (at most 14 characters are used).
    public mutating func startDocument(dateTime: String) {
        let s = settings
        put("\u{1b}%-12345X@PJL JOB\n")
        put("@PJL SET JAMRECOVERY=OFF\n")
        put("@PJL SET DENSITY=\(s.density)\n")
        put("@PJL SET ECONOMODE=\(s.economode ? "ON" : "OFF")\n")
        put("@PJL SET RET=MEDIUM\n")
        put("@PJL INFO STATUS\n")
        put("@PJL USTATUS DEVICE = ON\n")
        put("@PJL USTATUS JOB = ON\n")
        put("@PJL USTATUS PAGE = ON\n")
        put("@PJL USTATUS TIMED = 30\n")
        put("@PJL SET JOBATTR=\"JobAttr4=")
        put(Array(Array(dateTime.utf8).prefix(14)))
        put("\"")
        put([0])
        put("\u{1b}%-12345X")

        switch s.language {
        case .zjs:
            put("JZJZ")
            zjsChunk(.startDoc, rsvd: 2 * 12, items: 2, size: 2 * 12)
            zjsItem(.dmCollate, 0)
            zjsItem(.dmDuplex, 1)
        case .zjs1:
            put("JZJZ")
            zjsChunk(.startDoc, rsvd: 0x24, items: 3, size: 3 * 12)
            zjsItem(.dmCollate, 0)
            zjsItem(.dmDuplex, 1)
            zjsItem(.pageCount, 0)
        case .xqx:
            put(",XQX")
            xqxChunk(.startDoc, items: 7)
            xqxItem(0x8000_0000, 84)
            xqxItem(0x1000_0005, 1)
            xqxItem(0x1000_0001, 0)
            xqxItem(XQXI.dmDuplex, 0)
            xqxItem(0x1000_0000, 0)
            xqxItem(0x1000_0003, 1)
            xqxItem(XQXI.end, 0xdead_beef)
        }
    }

    public mutating func endDocument() {
        if settings.language.isZjStream {
            zjsChunk(.endDoc, rsvd: 0, items: 0, size: 0)
        } else {
            xqxChunk(.endDoc, items: 0)
        }
        put("\u{1b}%-12345X@PJL EOJ\n")
        put("\u{1b}%-12345X")
    }

    /// Size of the pieces the JBIG data is sent in (the printers misbehave
    /// with larger ones).
    public static let pieceSize = 65536

    /// Writes one page from its JBIG header and stripe data.
    public mutating func page(_ g: PageGeometry, bih: [UInt8], data: [UInt8]) {
        precondition(bih.count == 20)
        var pieces: [ArraySlice<UInt8>] = []
        var o = 0
        while o < data.count {
            let n = min(StreamWriter.pieceSize, data.count - o)
            pieces.append(data[o..<(o + n)])
            o += n
        }
        if settings.language.isZjStream {
            zjsPage(g, bih: bih, pieces: pieces)
        } else {
            xqxPage(g, bih: bih, pieces: pieces)
        }
    }

    private mutating func zjsPage(_ g: PageGeometry, bih: [UInt8], pieces: [ArraySlice<UInt8>]) {
        let s = settings
        let bpp = outputXRes / 600
        let z1 = s.language == .zjs1
        if z1 {
            // foo2zjs -z1: always 13 items, reserved field 0x9c, ECONOMODE
            // always present, no RET
            zjsChunk(.startPage, rsvd: 0x9c, items: 13, size: 13 * 12)
            zjsItem(.economode, s.economode ? 1 : 0)
        } else {
            let n = 13 + (s.economode ? 1 : 0)
            zjsChunk(.startPage, rsvd: UInt16(n * 12), items: UInt32(n), size: n * 12)
            if s.economode { zjsItem(.economode, 1) }
        }
        zjsItem(.videoX, g.width / bpp)
        zjsItem(.videoY, g.height)
        zjsItem(.videoBPP, bpp)
        zjsItem(.rasterX, g.width)
        zjsItem(.rasterY, g.height)
        zjsItem(.nbie, 1)
        zjsItem(.resolutionX, 600)
        zjsItem(.resolutionY, outputYRes)
        if !z1 { zjsItem(.ret, 1) }
        zjsItem(.dmDefaultSource, s.source)
        zjsItem(.dmCopies, 1)
        zjsItem(.dmPaper, g.paperCode)
        zjsItem(.dmMediaType, s.mediaType)

        zjsChunk(.jbigBIH, rsvd: 0, items: 0, size: 20)
        put(bih)

        // the last piece is padded to 4 bytes plus 16 extra zero bytes
        for (n, piece) in pieces.enumerated() {
            let pad = n == pieces.count - 1 ? 16 + 4 * ((piece.count + 3) / 4) - piece.count : 0
            zjsChunk(.jbigBID, rsvd: 0, items: 0, size: piece.count + pad)
            put(piece)
            put([UInt8](repeating: 0, count: pad))
        }
        zjsChunk(.endJBIG, rsvd: 0, items: 0, size: 0)
        zjsChunk(.endPage, rsvd: 0, items: 0, size: 0)
    }

    private mutating func xqxPage(_ g: PageGeometry, bih: [UInt8], pieces: [ArraySlice<UInt8>]) {
        let s = settings
        let bpp = outputXRes / 600
        xqxChunk(.startPage, items: 15)
        xqxItem(0x8000_0000, 180)
        xqxItem(XQXI.copies, 1)
        xqxItem(XQXI.dmDefaultSource, s.source)
        xqxItem(XQXI.dmMediaType, s.mediaType)
        xqxItem(0x2000_0007, 1)
        xqxItem(XQXI.resolutionX, 600)
        xqxItem(XQXI.resolutionY, outputYRes)
        xqxItem(XQXI.rasterX, g.jbigWidth)
        xqxItem(XQXI.rasterY, g.height)
        xqxItem(XQXI.videoBPP, bpp)
        xqxItem(XQXI.videoX, g.width / bpp)
        xqxItem(XQXI.videoY, g.height)
        xqxItem(XQXI.economode, s.economode ? 1 : 0)
        xqxItem(XQXI.dmPaper, g.paperCode)
        xqxItem(XQXI.end, 0xdead_beef)

        for (n, piece) in pieces.enumerated() {
            let first = n == 0
            xqxChunk(.startPlane, items: 4)
            xqxItem(0x8000_0000, first ? 64 : 48)
            xqxItem(0x4000_0000, 0)
            if first {
                be32(XQXI.bih)
                be32(20)
                put(bih)
            } else {
                xqxItem(0x4000_0003, 1)
            }
            xqxItem(XQXI.end, 0xdead_beef)
            xqxChunk(.jbig, items: UInt32(piece.count))
            put(piece)
            xqxChunk(.endPlane, items: 0)
        }
        xqxChunk(.endPage, items: 0)
    }
}
