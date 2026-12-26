// SPDX-License-Identifier: Apache-2.0

// The job settings, from the PPD and the job's options.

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

/// The resolution foo2zjs and foo2xqx are given: "1200x600".
public let outputXRes = 1200
public let outputYRes = 600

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

/// HP's media type codes (DMMEDIATYPE) for the PPD's MediaType choices.
public let mediaTypeCodes: [(String, Int)] = [
    ("Plain", 1), ("Standard", 1), ("Transparency", 2),
    ("Light", 258), ("Cardstock", 261), ("Heavy", 262),
    ("Rough", 263), ("Labels", 265), ("Envelope", 267),
    ("Vellum", 273), ("Color", 512), ("Letterhead", 513),
    ("Preprinted", 514), ("Prepunched", 515), ("Recycled", 516),
]

extension JobSettings {
    /// Applies the PPD's attributes and the job's options.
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
            let l = v.lowercased()
            for (n, c) in mediaTypeCodes where n.lowercased() == l { mediaType = c }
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
