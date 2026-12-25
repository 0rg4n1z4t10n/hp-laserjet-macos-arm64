// SPDX-License-Identifier: Apache-2.0

// The job settings and page geometry the stream formats are built from.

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
