// commandtohpjbig: the CUPS command filter (application/vnd.cups-command)
// for the printers whose settings interface reports supply levels: the
// LaserJet Pro P1100, P1560 and P1600 series and the M1130/M1210 MFPs.
// macOS sends "ReportLevels" when Printers & Scanners shows supply levels;
// like HP's usbink, this reads /DevMgmt/ConsumableConfigDyn.xml from the
// printer (over USB, or its web server for a network queue) and answers
// with "ATTR: marker-levels=...".
//
//   commandtohpjbig job user title copies options [file]   (run by CUPS)
//   commandtohpjbig --report [URI] [-v]   print what the printer reports
//
// Copyright (C) 2026 hpjbig contributors.  GNU GPL, version 2 or later.

import Darwin
import Foundation
import HPJBIGCore
import HPJBIGWifi

setvbuf(stderr, nil, _IONBF, 0)

func line(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// The way to reach the printer's settings for a CUPS device URI.
func transport(for uri: String) throws -> LEDMTransport? {
    guard let u = URLComponents(string: uri), let scheme = u.scheme?.lowercased() else { return nil }
    switch scheme {
    case "usb":
        let serial = u.queryItems?.first { $0.name == "serial" }?.value
        return try USBTransport(pid: -1, verbose: 0, serial: serial)
    case "socket", "ipp", "ipps", "http", "https", "lpd":
        guard let h = u.host, !h.isEmpty else { return nil }
        // An IPv6 address is taken whole (no port), as the Wi-Fi tool does.
        return TCPTransport(spec: h.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    default:
        return nil   // dnssd:// and others: no address to reach
    }
}

/// Reads the supply page.  Nil (with a DEBUG line) when it can't.
func readSupplies(uri: String, verbose: Bool) -> [Supply]? {
    var warnings: [String] = []
    transportWarn = { warnings.append($0) }
    do {
        guard let t = try transport(for: uri) else {
            line("DEBUG: no way to ask \(uri) for its supply levels")
            return nil
        }
        let c = LEDMClient(transport: t)
        c.log = { _ in }
        let r = c.get("/DevMgmt/ConsumableConfigDyn.xml", timeout: 20)
        if verbose { print(String(decoding: r.body, as: UTF8.self)) }
        guard r.code == 200 else {
            line("DEBUG: supply levels not available from \(t.whereDescription) (HTTP \(r.code))"
                 + (warnings.last.map { ": \($0)" } ?? ""))
            return nil
        }
        return parseSupplies(r.body)
    } catch {
        line("DEBUG: supply levels: \(error)")
        return nil
    }
}

let args = CommandLine.arguments
let env = ProcessInfo.processInfo.environment

if args.count >= 2 && args[1] == "--report" {
    let verbose = args.contains("-v")
    let uri = args.dropFirst(2).first { $0 != "-v" } ?? env["DEVICE_URI"] ?? "usb://"
    guard let sup = readSupplies(uri: uri, verbose: verbose) else { exit(1) }
    if sup.isEmpty { print("The printer listed no supplies.") }
    for s in sup {
        print("\(s.type.isEmpty ? "supply" : s.type) \(s.color): "
              + "\(s.level.map { "\($0)%" } ?? "level unknown"), state \(s.state.isEmpty ? "?" : s.state)"
              + (s.quantityState.isEmpty ? "" : ", measured \(s.quantityState)")
              + (s.brand.isEmpty ? "" : ", brand \(s.brand)")
              + (s.productNumber.isEmpty ? "" : ", \(s.productNumber)"))
    }
    for l in markerLines(sup) { print(l) }
    exit(0)
}

if args.count < 6 || args.count > 7 {
    line("Usage: commandtohpjbig job-id user title copies options [file]")
    exit(1)
}

// The command file: "#CUPS-COMMAND" then one command per line.
let input: Data
if args.count == 7 {
    guard let d = FileManager.default.contents(atPath: args[6]) else {
        line("ERROR: Unable to open command file")
        exit(1)
    }
    input = d
} else {
    input = FileHandle.standardInput.readDataToEndOfFile()
}
let commands = String(decoding: input, as: UTF8.self)
    .split(whereSeparator: { $0.isNewline })   // "\r\n" is one Character
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty && !$0.hasPrefix("#") }

for cmd in commands {
    let name = cmd.split(separator: " ").first.map(String.init) ?? cmd
    switch name {
    case "ReportLevels":
        let uri = env["DEVICE_URI"] ?? ""
        if let sup = readSupplies(uri: uri, verbose: false) {
            for s in sup {
                line("DEBUG: supply \(s.type) \(s.color) level \(s.level.map(String.init) ?? "?") "
                     + "state \(s.state) measured \(s.quantityState) brand \(s.brand)")
            }
            let lines = markerLines(sup)
            if lines.isEmpty { line("DEBUG: the printer listed no toner") }
            for l in lines { line(l) }
        }
    default:
        line("DEBUG: Unsupported command \(name)")
    }
}
exit(0)
