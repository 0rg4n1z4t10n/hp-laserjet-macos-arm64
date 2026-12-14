// What the printer says about itself, turned into CUPS printer-state-reasons
// and marker (supply level) attributes, the way HP's macOS driver reported
// them:
//
// - During a job HP's filters (rastertozjs, rasterToHPZJS) asked for PJL
//   status (USTATUS DEVICE/JOB/PAGE), read the replies on the CUPS back
//   channel and wrote "STATE: +media-empty-error", "+media-jam-error",
//   "+toner-empty-error" and the like.  Our job header asks for the same
//   status; `PJLStateTracker` turns it into the same lines.  HP had two
//   ways of doing this, one per filter (`HPStatusStyle`).
// - For supply levels HP's usbink (P1100/P1560/P1600, M1130/M1210) fetched
//   /DevMgmt/ConsumableConfigDyn.xml from the printer's settings interface
//   and wrote "ATTR: marker-levels=...".  `parseSupplies` reads that page.
//
// The PJL code ranges follow HP's PJL Technical Reference, as HPLIP's
// base/status.py maps them (copyright HP Development Company, L.P.;
// GPL-2.0-or-later).
//
// Copyright (C) 2026 hpjbig contributors.  GNU GPL, version 2 or later.

import Foundation

// MARK: PJL status

/// One PJL reply ("@PJL USTATUS DEVICE", "@PJL INFO STATUS", ...).
public struct PJLMessage: Equatable {
    public var header: String               // "@PJL USTATUS DEVICE"
    public var lines: [String]              // the lines after the header
    public var fields: [String: String]     // KEY=VALUE lines, keys upper-cased, quotes removed

    public var code: Int? { fields["CODE"].flatMap { Int($0) } }
    public var display: String { fields["DISPLAY"] ?? "" }
    /// "@PJL USTATUS JOB" with an END line.
    public var isJobEnd: Bool { header.uppercased().hasSuffix("USTATUS JOB") && lines.contains { $0.uppercased() == "END" } }
    public var isDeviceStatus: Bool {
        let h = header.uppercased()
        return h.hasSuffix("USTATUS DEVICE") || h.hasSuffix("INFO STATUS") || h.hasSuffix("USTATUS TIMED")
    }
}

/// Splits the back channel's bytes into PJL replies; each ends with a form
/// feed.  Bytes that are not PJL (a reply to something else) are skipped.
public struct PJLReplySplitter {
    var pending: [UInt8] = []
    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [PJLMessage] {
        pending += bytes
        if pending.count > 65536 { pending.removeFirst(pending.count - 65536) }
        var out: [PJLMessage] = []
        while let ff = pending.firstIndex(of: 0x0c) {
            let chunk = Array(pending[..<ff])
            pending.removeFirst(ff + 1)
            if let m = PJLReplySplitter.parse(chunk) { out.append(m) }
        }
        return out
    }

    static func parse(_ chunk: [UInt8]) -> PJLMessage? {
        let text = String(decoding: chunk, as: UTF8.self)
        guard let at = text.range(of: "@PJL") else { return nil }
        let lines = text[at.lowerBound...]
            .split(whereSeparator: { $0.isNewline })   // "\r\n" is one Character
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let header = lines.first else { return nil }
        var fields: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let eq = l.firstIndex(of: "=") else { continue }
            let k = l[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            var v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.count >= 2 && v.hasPrefix("\"") && v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
            fields[k] = v
        }
        return PJLMessage(header: header, lines: Array(lines.dropFirst()), fields: fields)
    }
}

/// What a PJL device status code means for CUPS.
public enum PJLCondition: Equatable {
    case ready                      // online, printing, warming up, ...
    case warning(String)            // a printer-state-reason that doesn't stop the job
    case error(String)              // a printer-state-reason that stops it until fixed
    case other                      // something we don't map; shown as the printer's text
}

/// HP's own table, from the rastertozjs filter it shipped for the P1100,
/// P1560, P1600, M1130 and M1210 families (read from HP's program in CI by
/// scripts/hp-status-tables.py): the PJL status codes HP's driver
/// reported, the condition it named, and the printer-state-reason it set
/// (always as "-error").  For each of these codes HP's filter first cleared
/// the printer's state reasons, then showed a message and set the reason.
/// Codes not listed changed nothing.
public let hpStatusTable: [(codes: ClosedRange<Int>, condition: String)] = [
    (10001...10001, "PrinterReady"), (10003...10003, "PrinterReady"), (10023...10023, "PrinterReady"),
    (40021...40021, "CoverOpen"),
    (40120...40120, "ManualDuplex"), (40121...40121, "ManualDuplex"), (40131...40131, "ManualDuplex"),
    (40600...40600, "TonerMissing"),
    (41100...41199, "ManualFeed"),
    (41002...41004, "OutOfPaper"),
    (42000...42000, "InputJam"), (42001...42001, "OutputJam"), (42002...42002, "InputJam"),
    (42003...42003, "OutputJam"), (42004...42004, "InputJam"), (42005...42005, "DoorOpen"),
    (50003...50003, "EngineFuser"), (50005...50005, "EngineScanner"), (50007...50007, "EngineComm"),
]

/// HP's condition -> printer-state-reason, from the same filter.
public let hpStateReasons: [String: String] = [
    "CoverOpen": "cover-open", "DoorOpen": "cover-open",
    "OutOfPaper": "media-empty", "ManualDuplex": "media-needed", "ManualFeed": "media-needed",
    "TonerMissing": "toner-empty", "InputJam": "media-jam", "OutputJam": "media-jam",
    "EngineFuser": "connecting-to-device", "EngineScanner": "connecting-to-device",
    "EngineComm": "connecting-to-device",
]

/// The message HP's driver showed for each condition (from the
/// *cupsIPPReason entries of HP's PPDs; worded here in our own words).
/// HP's PPDs had none for DoorOpen, so it showed no message for it.
public let hpConditionMessages: [String: String] = [
    "PrinterReady": "Printer ready",
    "CoverOpen": "Cover open: the print cartridge door is open, or the print cartridge is missing.",
    "ManualDuplex": "Manual duplex: without turning the stack, move the printed pages from the output bin to the input tray, printed side down, keeping any blank sheets. Then press the Go button.",
    "TonerMissing": "Toner missing: the print cartridge door is open, or the print cartridge is missing.",
    "ManualFeed": "Manual feed: load paper in the manual feed tray and press the Go button.",
    "OutOfPaper": "Out of paper or misfeed: add or reload paper and press the Go button.",
    "InputJam": "Paper jam where the paper goes in: remove the jammed paper and close the print cartridge door.",
    "OutputJam": "Paper jam where the paper comes out: remove the jammed paper and close the print cartridge door.",
    "EngineFuser": "Internal printer error (fuser)",
    "EngineScanner": "Internal printer error (laser scanner)",
    "EngineComm": "Internal printer error (engine communication)",
]

public func hpCondition(_ code: Int) -> String? {
    hpStatusTable.first { $0.codes.contains(code) }?.condition
}

public func pjlCondition(_ code: Int) -> PJLCondition {
    if let c = hpCondition(code) {
        if let r = hpStateReasons[c] { return .error(r) }
        return .ready
    }
    // Codes HP's table doesn't list, as HPLIP's base/status.py reads them.
    // HP's driver ignored these; they only add to what it showed.
    switch code {
    case 10006, 10200, 10218, 40038: return .warning("toner-low")
    case 10000..<11000: return .ready
    case 11000..<16000: return .ready       // background paper loading, tray and bin status
    case 30000..<31000: return .ready       // conditions the printer continues from by itself
    case 40000..<41000: return .other       // other operator intervention
    case 41000..<42000: return .error("media-empty")   // "load paper" (41xyy: tray x, media yy)
    case 42000..<43000, 44000..<45000: return .error("media-jam")
    default: return .other
    }
}

/// Which of HP's two filters a model used, and so how HP reported its
/// state (the PPD's *hpjbigStatus).
public enum HPStatusStyle: String {
    /// rastertozjs, for the P1100, P1560, P1600, M1130 and M1210 families:
    /// HP's status table (`hpStatusTable`).  Each listed code replaced the
    /// reasons before it, and showed a message.
    case p1100
    /// rasterToHPZJS and commandToHPZJS (hplaserjetzjs.bundle), for the
    /// 1022, M1319f, P2035, P1005 to P1009, P1505, M1005, M1120 and P2014:
    /// `hpzjsReasons`.  Reasons added up until the printer said it was
    /// ready, which cleared the errors; the rest stayed until the job ended.
    case hpzjs

    /// Old PPDs without *hpjbigStatus: by protocol (only the LaserJet
    /// Professional M1130/M1210 MFPs, which speak XQX, break this rule).
    public static func forProtocol(_ language: PrinterLanguage) -> HPStatusStyle {
        language == .zjs ? .p1100 : .hpzjs
    }
}

/// The printer-state-reasons rasterToHPZJS and commandToHPZJS gave each PJL
/// status code (their printerStateReasonsForCode: method, read from HP's
/// programs in CI by scripts/hp-objc-methods.py).  Full keywords; one
/// without a suffix is a report, which Print Center doesn't show as an alert.
public func hpzjsReasons(_ code: Int) -> [String] {
    // HP's toner codes: offsets 0-3 and 9-12 from 10200, 10300, 40200, 40300
    func tonerBits(_ base: Int) -> Bool {
        let o = code - base
        return o >= 0 && o <= 12 && (0x1e0f >> o) & 1 == 1
    }
    switch code {
    case 10006: return ["toner-low-warning"]
    case _ where tonerBits(10200): return ["toner-low-warning"]
    case _ where tonerBits(10300): return ["toner-empty-error"]
    case 40021: return ["cover-open-error"]
    case 40022: return ["media-jam-error"]
    case 40038: return ["toner-empty-error"]
    case _ where tonerBits(40200): return ["toner-low-warning"]
    case _ where tonerBits(40300): return ["toner-empty-error"]
    case 40800..<40808: return ["toner-low-warning"]
    case 40900..<40908: return ["toner-empty-error"]
    default: break
    }
    switch code {
    case 20000...27999: return ["other-warning", "com.hp.\(code)-warning"]
    case 40000...40999: return ["other-error", "com.hp.\(code)-error"]
    case 41000...41999: return ["media-empty-error"]
    case 42000...42999, 44000...44999: return ["media-jam-error"]
    default: return ["other", "com.hp.\(code)"]
    }
}

/// Follows the printer's state during a job and says which "STATE:" lines
/// to write: the reasons it sets and clears are only the ones it set itself.
public struct PJLStateTracker {
    public private(set) var reasons: Set<String> = []     // full keywords, e.g. "media-empty-error"
    public private(set) var jobEnded = false
    public private(set) var stopped = false               // an error reason is set now
    var lastCode = 0
    public let style: HPStatusStyle
    public init(style: HPStatusStyle = .p1100) { self.style = style }

    /// The stderr lines (without newline) for one reply.
    public mutating func handle(_ m: PJLMessage) -> [String] {
        if m.isJobEnd { jobEnded = true }
        guard m.isDeviceStatus, let code = m.code else { return [] }
        if style == .hpzjs { return handleHPZJS(code) }
        var want = reasons.filter { $0.hasSuffix("-warning") }   // warnings stay until "ready"
        var lines: [String] = []
        switch pjlCondition(code) {
        case .ready:
            want = []
        case let .warning(r):
            want = [r + "-warning"]
        case let .error(r):
            // HP's filter cleared the old reasons before setting a new one.
            want = hpCondition(code) != nil ? [r + "-error"] : want.union([r + "-error"])
        case .other:
            want = reasons
            if code >= 40000, !m.display.isEmpty { lines.append("INFO: Printer: \(m.display)") }
        }
        // HP showed its message each time the printer's code changed.
        if let c = hpCondition(code), let msg = hpConditionMessages[c], code != lastCode {
            lines.append("INFO: " + msg)
        }
        lastCode = code
        return apply(want, lines)
    }

    /// As rasterToHPZJS did (its handleDeviceStatusResponse:): "ready"
    /// (10001, 10003, 10023) clears the errors it set; code 0 does nothing;
    /// any other code adds its reasons to those already set.
    mutating func handleHPZJS(_ code: Int) -> [String] {
        switch code {
        case 0: return []
        case 10001, 10003, 10023:
            return apply(reasons.filter { !$0.hasSuffix("-error") }, [])
        default:
            return apply(reasons.union(hpzjsReasons(code)), [])
        }
    }

    mutating func apply(_ want: Set<String>, _ lines: [String]) -> [String] {
        var lines = lines
        let gone = reasons.subtracting(want).sorted()
        let new = want.subtracting(reasons).sorted()
        if !gone.isEmpty { lines.append("STATE: -" + gone.joined(separator: ",")) }
        if !new.isEmpty { lines.append("STATE: +" + new.joined(separator: ",")) }
        reasons = want
        stopped = reasons.contains { $0.hasSuffix("-error") }
        return lines
    }

    /// Lines that clear everything this tracker set (at the end of a job).
    public mutating func clearAll() -> [String] {
        defer { reasons = []; stopped = false }
        return reasons.isEmpty ? [] : ["STATE: -" + reasons.sorted().joined(separator: ",")]
    }
}

// MARK: supply levels (LEDM ConsumableConfigDyn)

public struct Supply: Equatable {
    public var type = ""            // "toner", "tonerCartridge", ...
    public var color = ""           // "Black"
    public var level: Int? = nil    // percent remaining, nil when unknown
    public var state = ""           // "ok", "low", "veryLow", "missing", ...
    public var quantityState = ""   // "positive", "unknown", ...
    public var brand = ""           // "HP", or another maker's name for third-party toner
    public var productNumber = ""   // "CE285A"

    public var isToner: Bool {
        ["toner", "tonercartridge", "rechargeabletoner"].contains(type.lowercased())
    }
}

/// Reads ConsumableConfigDyn.xml.  Only the elements HPLIP reads.
public func parseSupplies(_ xml: [UInt8]) -> [Supply] {
    var out: [Supply] = []
    var p = 0
    while let (c, next) = xmlElement(xml, p, xml.count, "ConsumableInfo") {
        p = next
        var s = Supply()
        s.type = xmlText(xml, c.start, c.end, "ConsumableTypeEnum", limit: 63) ?? ""
        s.color = xmlText(xml, c.start, c.end, "MarkerColor", limit: 63) ?? ""
        if let l = xmlText(xml, c.start, c.end, "ConsumablePercentageLevelRemaining", limit: 15),
           let v = Int(l.trimmingCharacters(in: .whitespaces)), (0...100).contains(v) {
            s.level = v
        }
        s.state = xmlText(xml, c.start, c.end, "ConsumableState", limit: 31) ?? ""
        s.quantityState = xmlText(xml, c.start, c.end, "MeasuredQuantityState", limit: 31) ?? ""
        s.brand = xmlText(xml, c.start, c.end, "Brand", limit: 63) ?? ""
        s.productNumber = xmlText(xml, c.start, c.end, "ProductNumber", limit: 31)
            ?? xmlText(xml, c.start, c.end, "ConsumableSelectibilityNumber", limit: 31) ?? ""
        out.append(s)
    }
    return out
}

/// The CUPS lines for a ReportLevels command: one black toner marker.
/// A level the printer can't measure (third-party toner usually) is -2,
/// which CUPS and macOS show as unknown; -3 when the printer only says
/// some is left.
public func markerLines(_ supplies: [Supply]) -> [String] {
    let toner = supplies.first { $0.isToner && $0.state.lowercased() != "missing" } ?? supplies.first { $0.isToner }
    guard let t = toner else { return [] }
    var level: Int
    let st = t.state.lowercased()
    if st == "missing" {
        level = 0
    } else if let l = t.level, !(l == 0 && t.quantityState.lowercased() == "unknown") {
        level = l
    } else {
        level = st == "ok" ? -3 : -2
    }
    var lines = ["ATTR: marker-colors=#000000 marker-levels=\(level) marker-low-levels=10 "
                 + "marker-high-levels=100 marker-names=Black marker-types=toner"]
    let low = ["low", "verylow"].contains(st) || (level >= 0 && level <= 10 && st != "missing")
    let empty = st == "missing" || level == 0
    lines.append(empty ? "STATE: +toner-empty-warning" : "STATE: -toner-empty-warning")
    lines.append(low && !empty ? "STATE: +toner-low-warning" : "STATE: -toner-low-warning")
    return lines
}
