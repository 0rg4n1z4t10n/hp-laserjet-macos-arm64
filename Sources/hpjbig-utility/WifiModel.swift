// The work behind the Printer Utility window: the same LEDM requests as the
// hpjbig-wifi command (status, scan, join), run off the main thread.
//
// Copyright (C) 2026 hpjbig contributors.  GNU GPL, version 2 or later.

import Foundation
import HPJBIGCore
import HPJBIGWifi

struct NetworkRow: Identifiable, Hashable {
    var id: String { ssid }
    var ssid: String
    var signal: Int          // the printer's SignalStrength, -1 when unknown
    var security: String     // "wpa", "wep", "none" or "" (unknown)
    var channel: String
    var mode: String

    var securityLabel: String {
        if security.isEmpty { return "Unknown" }
        switch securityKind(security) {
        case .open: return "Open"
        case .wep: return "WEP"
        case .wpa: return security.lowercased() == "wpa" ? "WPA/WPA2" : security.uppercased().replacingOccurrences(of: "_", with: " ")
        }
    }
    var needsPassword: Bool { securityKind(security) != .open }
}

enum Connection: String, CaseIterable, Identifiable {
    case usb = "USB cable"
    case network = "Network address"
    var id: String { rawValue }
}

final class WifiModel: ObservableObject {
    @Published var connection: Connection = .usb
    @Published var address = ""

    @Published var busy: String? = nil              // what is running, if anything
    @Published var printer = ""                     // where the printer was reached
    @Published var adapterPower = ""
    @Published var currentNetwork = ""
    @Published var currentAddress = ""
    @Published var networks: [NetworkRow] = []
    @Published var scanned = false
    @Published var error: String? = nil
    @Published var joined: String? = nil            // the printer's new address after a join

    private let queue = DispatchQueue(label: "hpjbig.utility.ledm")
    private var warnings: [String] = []

    init() {
        transportWarn = { [weak self] s in
            DispatchQueue.main.async { self?.warnings.append(s) }
        }
    }

    // MARK: running a request

    private struct Failure: Error, CustomStringConvertible { let description: String }

    /// Opens the printer, finds its Wi-Fi adapter and runs `body` on the
    /// work queue, then `done` on the main thread with its result.
    private func run<T>(_ what: String, _ body: @escaping (LEDMClient, WifiAdapter) throws -> T,
                        done: @escaping (T) -> Void) {
        guard busy == nil else { return }
        let conn = connection
        let host = address.trimmingCharacters(in: .whitespaces)
        if conn == .network && host.isEmpty {
            error = "Type the printer's network address, for example 192.168.1.20."
            return
        }
        busy = what
        error = nil
        warnings = []
        queue.async {
            let result: Result<(T, String), Error> = Result {
                let transport: LEDMTransport = conn == .usb
                    ? try USBTransport(pid: -1, verbose: 0)
                    : TCPTransport(spec: host)
                let client = LEDMClient(transport: transport)
                client.log = { _ in }
                let ad = try client.findWifiAdapter()
                return (try body(client, ad), transport.whereDescription)
            }
            DispatchQueue.main.async {
                self.busy = nil
                switch result {
                case let .success((value, place)):
                    self.printer = place
                    done(value)
                case let .failure(e):
                    self.error = WifiModel.explain(e, conn: conn, warnings: self.warnings)
                }
            }
        }
    }

    static func explain(_ e: Error, conn: Connection, warnings: [String]) -> String {
        var s: String
        if let t = e as? TransportError, case .noPrinter = t {
            s = "No HP printer was found on USB. Connect the printer to this Mac with a USB cable and turn it on."
        } else if let t = e as? TransportError, case .noSettingsInterface = t {
            s = "The HP printer on USB has no settings interface. This works with the LaserJet Pro P1100w series "
                + "and the M1217nfw and M1218nfs."
        } else if let t = e as? TransportError, case .busy = t {
            s = "Another program is using the printer's settings. Quit HP's or other printer utilities and try again."
        } else if let t = e as? LEDMError, case .noAdapterList(-1) = t {
            s = conn == .usb ? "The printer did not answer over USB. Turn it off and on, then try again."
                             : "The printer did not answer at that address."
        } else {
            s = "\(e)"
            if let f = s.first { s = f.uppercased() + s.dropFirst() }
            if !s.hasSuffix(".") { s += "." }
        }
        if let w = warnings.last { s += "\n(\(w))" }
        return s
    }

    // MARK: actions

    func refresh() {
        run("Reading the printer's Wi-Fi settings…", { c, ad in (ad, c.status(ad)) }) { r in
            self.adapterPower = r.0.power
            self.currentNetwork = r.1.ssid
            self.currentAddress = usableIP(r.1.ip) ? r.1.ip : ""
        }
    }

    func scan() {
        run("Looking for networks…", { c, ad -> [WifiNetwork] in
            if ad.power.lowercased() != "on" { c.setPower(ad, "on") }
            do { return try c.scan(ad) } catch { throw Failure(description: "\(error)") }
        }) { nets in
            var best: [String: NetworkRow] = [:]
            for n in nets {
                let row = NetworkRow(ssid: n.ssid, signal: Int(n.strength) ?? -1, security: n.encryption,
                                     channel: n.channel, mode: n.mode)
                if let b = best[n.ssid], b.signal >= row.signal { continue }
                best[n.ssid] = row
            }
            self.networks = best.values.sorted {
                $0.signal != $1.signal ? $0.signal > $1.signal
                    : $0.ssid.localizedCaseInsensitiveCompare($1.ssid) == .orderedAscending
            }
            self.scanned = true
        }
    }

    /// Checks a password before anything is sent.  Nil when it is fine.
    static func passwordProblem(_ password: String, security: String) -> String? {
        let l = password.utf8.count
        switch securityKind(security) {
        case .open: return nil
        case .wep: return l == 0 ? "Type the network's password." : nil
        case .wpa: return l < 8 || l > 63 ? "A WPA password has 8 to 63 characters." : nil
        }
    }

    /// Sends the network settings, then waits up to `wait` seconds for the
    /// printer to report an address on that network.
    func join(ssid: String, security: String, mode: String, password: String, wait: Int = 90) {
        var enc = wordOnly(String(security.prefix(31)))
        if enc.isEmpty { enc = "wpa" }
        let open = securityKind(enc) == .open
        let m = mode.isEmpty ? "infrastructure" : mode
        joined = nil
        run("Sending the settings for “\(ssid)”…", { c, ad -> String? in
            if ad.power.lowercased() != "on" { c.setPower(ad, "on") }
            let attempts = c.join(ad, ssid: ssid, mode: m, security: enc, password: open ? nil : password)
            guard let last = attempts.last, last.code == 200 || last.code == 204 else {
                let why = attempts.map { t in
                    "\(t.encryption): HTTP \(t.code)" + (t.reason.isEmpty ? "" : " (\(t.reason))")
                }.joined(separator: "; ")
                throw Failure(description: "The printer refused the network settings (\(why)). Check the password.")
            }
            DispatchQueue.main.async { self.busy = "The printer is joining “\(ssid)”…" }
            var t = 0
            while t < wait {
                sleep(5)
                let st = c.status(ad)
                if usableIP(st.ip) && st.ssid == ssid { return st.ip }
                t += 5
            }
            return nil
        }) { ip in
            self.currentNetwork = ip == nil ? self.currentNetwork : ssid
            if let ip = ip {
                self.currentAddress = ip
                self.joined = ip
            } else {
                self.error = "The printer took the settings but has not reported an address on “\(ssid)” yet. "
                    + "Check the password, then press Refresh in a minute."
            }
        }
    }
}
