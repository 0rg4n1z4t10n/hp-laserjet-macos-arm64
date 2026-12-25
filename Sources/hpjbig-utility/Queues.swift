// SPDX-License-Identifier: Apache-2.0
// The printers set up on this Mac with an hpjbig driver, and which of them
// Printers & Scanners opened the utility for.
//
// Copyright (C) 2026 hpjbig contributors.

import AppKit
import Foundation
import HPJBIGCore

enum Queues {
    /// Output of a CUPS command, in the C locale so it reads the same on
    /// every Mac.
    static func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The printers that use an hpjbig driver, Wi-Fi models first.
    static func hpjbig() -> [PrinterQueue] {
        var names = run("/usr/bin/lpstat", ["-e"]).split(whereSeparator: \.isNewline).map(String.init)
        if names.isEmpty {
            // Older lpstat: "printer NAME is idle.  enabled since ..."
            names = run("/usr/bin/lpstat", ["-p"]).split(whereSeparator: \.isNewline).compactMap { l in
                let w = l.split(separator: " ")
                return w.count > 1 && w[0] == "printer" ? String(w[1]) : nil
            }
        }
        var out: [PrinterQueue] = []
        for n in names where !n.isEmpty {
            let o = QueueParsing.parseOptions(run("/usr/bin/lpoptions", ["-p", n]))
            let model = o["printer-make-and-model"] ?? ""
            guard model.contains("hpjbig") else { continue }
            out.append(PrinterQueue(name: n, info: o["printer-info"] ?? "", model: model, uri: o["device-uri"] ?? ""))
        }
        return out.filter(\.hasWifi) + out.filter { !$0.hasWifi }
    }

}

/// What the app was opened with.  macOS doesn't document how Printers &
/// Scanners tells a printer's utility which printer it is for, so every
/// way is read (arguments, open and print events, URLs) and written to
/// ~/Library/Logs/hpjbig-utility.log; when none names a printer, the app
/// picks the hpjbig printer with Wi-Fi.
final class LaunchInfo: ObservableObject {
    static let shared = LaunchInfo()
    @Published var hints: [String] = []

    init() {
        var args = Array(CommandLine.arguments.dropFirst())
        var kept: [String] = []
        while !args.isEmpty {
            let a = args.removeFirst()
            if a.hasPrefix("-psn_") { continue }
            if a.hasPrefix("-NS") || a.hasPrefix("-Apple") { if !args.isEmpty { args.removeFirst() }; continue }
            if a == "-printer" || a == "--printer" { continue }
            kept.append(a)
        }
        hints = kept
        log("launched with arguments \(CommandLine.arguments.dropFirst())")
    }

    func add(_ more: [String], from what: String) {
        log("\(what): \(more)")
        if !more.isEmpty { hints = more + hints }
    }

    func log(_ s: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let url = dir.appendingPathComponent("hpjbig-utility.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

/// Reads open, print and URL events itself, whatever they carry (files,
/// URLs or plain text), so a printer named in any of them is found.
final class LaunchEvents: NSObject {
    func install() {
        let m = NSAppleEventManager.shared()
        let events: [(AEEventClass, AEEventID)] = [
            (AEEventClass(kCoreEventClass), AEEventID(kAEOpenDocuments)),
            (AEEventClass(kCoreEventClass), AEEventID(kAEPrintDocuments)),
            (AEEventClass(kInternetEventClass), AEEventID(kAEGetURL)),
        ]
        for (cls, id) in events {
            m.setEventHandler(self, andSelector: #selector(handle(_:withReply:)),
                              forEventClass: cls, andEventID: id)
        }
    }

    @objc func handle(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        var found: [String] = []
        func take(_ d: NSAppleEventDescriptor) {
            if let u = d.fileURLValue { found.append(u.path); return }
            if d.numberOfItems > 0 {
                for i in 1...d.numberOfItems { if let x = d.atIndex(i) { take(x) } }
                return
            }
            if let s = d.stringValue, !s.isEmpty { found.append(s) }
        }
        if let d = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) { take(d) }
        LaunchInfo.shared.add(found, from: "event \(event.eventClass.fourCC)/\(event.eventID.fourCC)")
    }
}

private extension UInt32 {
    var fourCC: String {
        let b = [UInt8(self >> 24 & 255), UInt8(self >> 16 & 255), UInt8(self >> 8 & 255), UInt8(self & 255)]
        return String(decoding: b.map { $0 >= 32 && $0 < 127 ? $0 : 63 }, as: UTF8.self)
    }
}
