// HP's "LEDM" settings interface: HTTP with XML bodies, used to set up the
// Wi-Fi of the LaserJet Pro P1100w series and similar printers.  The
// requests and XML follow HPLIP's base/LedmWifi.py
// (copyright HP Development Company, L.P.; GPL-2.0-or-later).  This is the
// part of src/hpjbig-wifi.c that does not touch the system; the transports
// (TCP and USB) are in the hpjbig-wifi program.

import Foundation

public let ledmAdapters = "/IoMgmt/Adapters"

/// Sends a whole HTTP request and returns the raw reply bytes read until
/// `replyComplete` says the reply is whole, or the timeout passes.  Nil
/// when nothing at all came back.
public protocol LEDMTransport {
    var whereDescription: String { get }
    func exchange(_ request: [UInt8], timeout: Int) -> [UInt8]?
}

// MARK: bytes helpers

@inline(__always) func lower(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c + 32 : c }
@inline(__always) func isSpace(_ c: UInt8) -> Bool { c == 32 || (c >= 9 && c <= 13) }
@inline(__always) func isHex(_ c: UInt8) -> Bool {
    (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102)
}

/// First index of `needle` in b[from..<to], or nil.
func find(_ needle: [UInt8], in b: [UInt8], from: Int = 0, to: Int? = nil, caseInsensitive: Bool = false) -> Int? {
    let end = to ?? b.count
    let n = needle.count
    if n == 0 { return from }
    var i = from
    while i + n <= end {
        var ok = true
        for j in 0..<n {
            let x = caseInsensitive ? lower(b[i + j]) : b[i + j]
            let y = caseInsensitive ? lower(needle[j]) : needle[j]
            if x != y { ok = false; break }
        }
        if ok { return i }
        i += 1
    }
    return nil
}

func hasPrefix(_ b: [UInt8], at i: Int, _ p: String, caseInsensitive: Bool) -> Bool {
    let pb = Array(p.utf8)
    if i + pb.count > b.count { return false }
    for j in 0..<pb.count {
        let x = caseInsensitive ? lower(b[i + j]) : b[i + j]
        let y = caseInsensitive ? lower(pb[j]) : pb[j]
        if x != y { return false }
    }
    return true
}

/// strtoul-style: skip spaces, read digits in `radix`.
func parseUInt(_ b: [UInt8], at i: Int, radix: Int) -> (value: Int, end: Int) {
    var p = i
    while p < b.count && isSpace(b[p]) { p += 1 }
    if p < b.count && b[p] == 43 { p += 1 }   // "+"
    var v = 0
    var any = false
    while p < b.count {
        let c = b[p]
        var d: Int
        if c >= 48 && c <= 57 { d = Int(c) - 48 }
        else if c >= 97 && c <= 122 { d = Int(c) - 87 }
        else if c >= 65 && c <= 90 { d = Int(c) - 55 }
        else { break }
        if d >= radix { break }
        v = min(v &* radix &+ d, Int(UInt32.max))
        p += 1
        any = true
    }
    return (v, any ? p : i)
}

/// The status code of "HTTP/x.y NNN ...", or nil.
func httpStatus(_ b: [UInt8]) -> Int? {
    guard hasPrefix(b, at: 0, "HTTP/", caseInsensitive: false) else { return nil }
    var p = 5
    let maj = parseUInt(b, at: p, radix: 10)
    if maj.end == p { return nil }
    p = maj.end
    guard p < b.count, b[p] == 46 else { return nil }   // "."
    p += 1
    let mnr = parseUInt(b, at: p, radix: 10)
    if mnr.end == p { return nil }
    let code = parseUInt(b, at: mnr.end, radix: 10)
    if code.end == mnr.end { return nil }
    return code.value
}

// MARK: HTTP

/// Is a reply complete?  Headers, then Content-Length bytes or the last chunk.
public func replyComplete(_ r: [UInt8]) -> Bool {
    let crlf2: [UInt8] = [13, 10, 13, 10]
    guard let hdrEnd = find(crlf2, in: r) else { return false }
    let bodyLen = r.count - (hdrEnd + 4)
    var l = 0
    while l < hdrEnd {
        guard let eol = find([13, 10], in: r, from: l), eol <= hdrEnd else { break }
        if hasPrefix(r, at: l, "Content-Length:", caseInsensitive: true) {
            return bodyLen >= parseUInt(r, at: l + 15, radix: 10).value
        }
        if hasPrefix(r, at: l, "Transfer-Encoding:", caseInsensitive: true),
           let c = find(Array("chunked".utf8), in: r, from: l, caseInsensitive: true), c < eol {
            return bodyLen >= 5 && Array(r[(r.count - 5)...]) == Array("0\r\n\r\n".utf8)
        }
        l = eol + 2
    }
    // No length: a reply with a status that has no body (204, 304, ...).
    let code = httpStatus(r) ?? 0
    return code == 204 || code == 304 || (code >= 100 && code < 200)
}

public struct HTTPReply {
    public var code: Int          // -1 when there was no usable reply
    public var body: [UInt8]
}

public final class LEDMClient {
    public let transport: LEDMTransport
    public var verbose = 0
    public var log: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }

    public init(transport: LEDMTransport) {
        self.transport = transport
    }

    func vlog(_ s: String) { if verbose > 0 { log(s) } }

    public func http(_ method: String, _ uri: String, xml: String? = nil, timeout: Int) -> HTTPReply {
        let body = Array((xml ?? "").utf8)
        var req = Array(("\(method) \(uri) HTTP/1.1\r\nHost: localhost\r\nUser-Agent: hpjbig-wifi\r\n"
            + "Content-Type: text/xml; charset=utf-8\r\nContent-Length: \(body.count)\r\n\r\n").utf8)
        req += body
        vlog(">>> \(method) \(uri)\n")
        if let x = xml { vlog(redactSecrets(x) + "\n") }   // never log a password
        defer { for i in req.indices { req[i] = 0 } }
        guard let raw = transport.exchange(req, timeout: timeout), !raw.isEmpty else {
            return HTTPReply(code: -1, body: [])
        }
        let code = httpStatus(raw) ?? -1
        let hdrEnd = find([13, 10, 13, 10], in: raw)
        let bodyStart = hdrEnd.map { $0 + 4 } ?? raw.count
        var out = Array(raw[bodyStart...])
        if let he = hdrEnd, let c = find(Array("chunked".utf8), in: raw, caseInsensitive: true), c < he {
            var dechunked: [UInt8] = []
            var p = bodyStart
            let end = raw.count
            while p < end {
                let (sz0, eol) = parseUInt(raw, at: p, radix: 16)
                guard sz0 != 0, var data = find([13, 10], in: raw, from: eol) else { break }
                data += 2
                let sz = data + sz0 > end ? end - data : sz0
                dechunked += raw[data..<(data + sz)]
                p = data + sz + 2
            }
            out = dechunked
        }
        vlog("<<< \(code) (\(out.count) bytes)\n")
        if verbose > 1 { vlog(redactSecrets(String(decoding: out, as: UTF8.self)) + "\n") }
        return HTTPReply(code: code, body: out)
    }

    /// GET with HPLIP's retries: 202 means "working on it, ask again".
    public func get(_ uri: String, timeout: Int) -> HTTPReply {
        var r = HTTPReply(code: -1, body: [])
        for attempt in 0..<40 {
            r = http("GET", uri, timeout: timeout)
            if r.code == 200 { return r }
            if r.code != 202 && attempt >= 1 { return r }
            sleep(1)
        }
        return r
    }
}

// MARK: tiny XML

public struct XMLRange {
    public let start: Int
    public let end: Int
}

/// Finds the next element whose local name is `local` (any namespace
/// prefix) in b[s..<end].  Returns its content range and the position after
/// the element.
public func xmlElement(_ b: [UInt8], _ s: Int, _ end: Int, _ local: String) -> (content: XMLRange, next: Int)? {
    let lb = Array(local.utf8)
    var p = s
    while p < end {
        guard let lt = b[p..<end].firstIndex(of: 60) else { return nil }   // "<"
        p = lt
        var q = p + 1
        if q < end && (b[q] == 47 || b[q] == 63 || b[q] == 33) { p += 1; continue }   // / ? !
        let name = q
        while q < end && !isSpace(b[q]) && b[q] != 62 && b[q] != 47 { q += 1 }
        let colon = b[name..<q].firstIndex(of: 58)
        let lname = colon.map { $0 + 1 } ?? name
        if q - lname != lb.count || !b[lname..<q].elementsEqual(lb) { p += 1; continue }
        guard let gt = b[q..<end].firstIndex(of: 62) else { return nil }
        if b[gt - 1] == 47 { return (XMLRange(start: gt, end: gt), gt + 1) }   // <x/>
        // closing tag: "</" + same qualified name + ">"
        let qn = q - name
        var c = gt + 1
        while c < end {
            guard let cc = find([60, 47], in: b, from: c, to: end) else { return nil }
            if end - cc >= qn + 3 && b[(cc + 2)..<(cc + 2 + qn)].elementsEqual(b[name..<q]) && b[cc + 2 + qn] == 62 {
                return (XMLRange(start: gt + 1, end: cc), cc + 3 + qn)
            }
            c = cc + 1
        }
        return nil
    }
    return nil
}

/// Text of the first element named `local` inside b[s..<end], trimmed, at
/// most `limit` bytes; nil when absent or when it holds markup.
public func xmlText(_ b: [UInt8], _ s: Int, _ end: Int, _ local: String, limit: Int = 255) -> String? {
    guard let (r, _) = xmlElement(b, s, end, local) else { return nil }
    var a = r.start, z = r.end
    while a < z && isSpace(b[a]) { a += 1 }
    while z > a && isSpace(b[z - 1]) { z -= 1 }
    if b[a..<z].contains(60) { return nil }
    return String(decoding: b[a..<min(z, a + limit)], as: UTF8.self)
}

/// LEDM sends SSIDs as hex.  Decode when it looks like hex.
public func unhex(_ s: String, limit: Int = 99) -> String {
    let b = Array(s.utf8)
    let hex = !b.isEmpty && b.count % 2 == 0 && b.allSatisfy(isHex)
    if !hex { return String(decoding: b.prefix(limit), as: UTF8.self) }
    var out: [UInt8] = []
    var i = 0
    while i + 1 < b.count && out.count < limit {
        let v = UInt8(String(decoding: b[i..<(i + 2)], as: UTF8.self), radix: 16) ?? 0
        out.append((v >= 0x20 && v != 0x7f) ? v : 63)   // "?"
        i += 2
    }
    return String(decoding: out, as: UTF8.self)
}

public func tohex(_ s: String) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var o: [UInt8] = []
    for c in s.utf8 { o += [digits[Int(c >> 4)], digits[Int(c & 15)]] }
    return String(decoding: o, as: UTF8.self)
}

/// Values that go back into XML must be plain words.
public func wordOnly(_ s: String) -> String {
    String(s.prefix(while: { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }))
}

/// The text of every element whose name speaks of a key or password,
/// replaced with "(hidden)", so verbose logs never show a Wi-Fi password.
public func redactSecrets(_ s: String) -> String {
    let b = Array(s.utf8)
    var o: [UInt8] = []
    o.reserveCapacity(b.count)
    var i = 0
    while i < b.count {
        o.append(b[i])
        guard b[i] == 60, i + 1 < b.count, b[i + 1] != 47 else { i += 1; continue }   // "<", not "</"
        var q = i + 1
        while q < b.count && b[q] != 62 { q += 1 }
        guard q < b.count else { i += 1; continue }
        o += b[(i + 1)...q]
        var nameEnd = i + 1
        while nameEnd < q && !isSpace(b[nameEnd]) && b[nameEnd] != 47 { nameEnd += 1 }
        let name = String(decoding: b[(i + 1)..<nameEnd], as: UTF8.self).lowercased()
        let local = name.split(separator: ":").last.map(String.init) ?? name
        i = q + 1
        let secret = ["passphrase", "password", "key", "psk", "secret"].contains { local.contains($0) }
        if secret && b[q - 1] != 47 && i < b.count && b[i] != 60 {
            while i < b.count && b[i] != 60 { i += 1 }
            o += Array("(hidden)".utf8)
        }
    }
    return String(decoding: o, as: UTF8.self)
}

/// What a refusal says, in one short line: the reply's text without markup.
public func replyReason(_ body: [UInt8]) -> String {
    var o: [UInt8] = []
    var inTag = false, space = false
    for c in body {
        if c == 60 { inTag = true; continue }
        if c == 62 { inTag = false; space = true; continue }
        if inTag { continue }
        if c <= 32 || c >= 127 { space = true; continue }
        if space && !o.isEmpty { o.append(32) }
        space = false
        o.append(c)
        if o.count >= 160 { break }
    }
    return String(decoding: o, as: UTF8.self)
}

/// The kind of security a network uses, whatever the firmware calls it
/// ("wpa", "WPA2", "WPA_PSK", "wpa2Psk", "WEP", "none", "open"...).
public enum SecurityKind { case open, wep, wpa }

public func securityKind(_ s: String) -> SecurityKind {
    let l = s.lowercased()
    if l.isEmpty || l == "none" || l == "open" { return .open }
    if l.contains("wep") { return .wep }
    return .wpa
}

/// The EncryptionType/AuthenticationMode pairs to offer the printer, in
/// order.  First what its own scan called the network, as HP's tools send it;
/// then what its saved profile uses; then the plain LEDM words.  Firmware
/// differs in which spelling it accepts (a P1102w answers 400 to some).
public func joinCandidates(scanned: String, saved: (encryption: String, auth: String)?) -> [(encryption: String, auth: String)] {
    var out: [(encryption: String, auth: String)] = []
    func add(_ enc: String, _ auth: String) {
        let e = wordOnly(enc), a = wordOnly(auth)
        if e.isEmpty || a.isEmpty || out.contains(where: { $0.encryption == e && $0.auth == a }) { return }
        out.append((encryption: e, auth: a))
    }
    let kind = securityKind(scanned)
    if kind == .open { return [("none", "open")] }
    add(scanned, scanned)
    if let sv = saved, securityKind(sv.encryption) == kind {
        add(sv.encryption, sv.auth.isEmpty ? sv.encryption : sv.auth)
    }
    if kind == .wep {
        add("wep", "wep")
    } else {
        add("wpa", "wpa")
        add("wpa2", "wpa2")
    }
    return Array(out.prefix(4))
}

public struct JoinAttempt {
    public var encryption: String
    public var code: Int
    public var reason: String
}

// MARK: LEDM

public struct WifiAdapter {
    public var name = "", type = "", power = ""
}

public struct WifiNetwork {
    public var ssid = "", mode = "", encryption = "", dbm = "", strength = "", channel = ""
}

public struct WifiStatus {
    public var ssid = "", ip = "", mask = "", gateway = "", method = "", host = ""
    public var encryption = "", auth = ""     // the saved network's security words
    public var ipSource = ""                  // where the address was found
}

/// A diagnosis code the printer's Wi-Fi adapter reports (VsaCodes.xml), as
/// HPLIP's wifi setup reads and shows them.
public struct VSACode: Equatable {
    public var rule = "", severity = ""
    public init(rule: String, severity: String) { self.rule = rule; self.severity = severity }
    /// HPLIP's explanation for the code (base/strings.py, vsa_NNN), in our
    /// own words.
    public var message: String {
        let n = Int(rule) ?? -1
        let text: String
        switch n {
        case 0: text = "An Ethernet cable is plugged in, which keeps the printer off Wi-Fi."
        case 1: text = "Your network was found, but an Ethernet cable is plugged in, which keeps the printer off Wi-Fi."
        case 2: text = "The printer's Wi-Fi radio is off."
        case 3: text = "The router is not broadcasting its network name."
        case 4: text = "The printer's Wi-Fi adapter is not working properly (possibly a hardware problem)."
        case 100: text = "The router may be filtering by MAC or IP address; allow the printer there."
        case 101: text = "The router's security settings don't match the ones saved in the printer."
        case 200: text = "The saved network has a router's factory-default name; another router may have the same name."
        case 201: text = "The printer cannot find the saved network. Is the router on and within reach?"
        case 202: text = "No other device was found on the ad hoc network."
        case 203: text = "Check that the network name matches exactly (names are case sensitive)."
        case 204: text = "The saved network name is empty."
        case 300, 301, 302, 303: text = "The printer uses a compatibility setting for older Wi-Fi devices."
        case 400: text = "The Wi-Fi signal is weak (below -85 dBm), so the connection may be unstable."
        case 401: text = "The network was found, but its signal is too weak (below -85 dBm) to connect."
        case 500: text = "Several access points share this network name; the printer uses the strongest."
        case 501: text = "Several access points share this network name, and some have different security settings."
        case 600: text = "The WEP key doesn't match the router's."
        case 601: text = "The network uses WEP, but no data has arrived yet. Try again in a few seconds."
        case 602: text = "The WEP key index doesn't match the router's."
        case 603: text = "The router wants a WPA password, and the one saved in the printer doesn't match it."
        case 604: text = "The WEP authentication method is not the default."
        case 605: text = "The WPA encryption method is not the default."
        case 606: text = "The WPA authentication method is not the default."
        default: text = "No description known for this code."
        }
        return "\(text) (VSA\(n >= 0 ? String(format: "%03d", n) : rule)\(severity.isEmpty ? "" : ", \(severity)"))"
    }
    /// Codes that mean the printer will not connect until the settings change.
    public var blocksJoining: Bool { [0, 2, 4, 101, 204, 600, 602, 603].contains(Int(rule) ?? -1) }
}

public enum LEDMError: Error, CustomStringConvertible {
    case noAdapterList(Int)
    case noWifiAdapter
    case scanFailed(Int)

    public var description: String {
        switch self {
        case let .noAdapterList(c): return "the printer did not list its network adapters (HTTP \(c))"
        case .noWifiAdapter: return "the printer reports no Wi-Fi adapter"
        case let .scanFailed(c): return "the network scan failed (HTTP \(c))"
        }
    }
}

func cut(_ s: String?, _ n: Int) -> String {
    guard let s = s else { return "" }
    return String(decoding: Array(s.utf8).prefix(n), as: UTF8.self)
}

extension LEDMClient {
    public func findWifiAdapter() throws -> WifiAdapter {
        let r = get(ledmAdapters, timeout: 30)
        if r.code != 200 { throw LEDMError.noAdapterList(r.code) }
        let b = r.body
        var p = 0
        while let (c, next) = xmlElement(b, p, b.count, "Adapter") {
            p = next
            var t = WifiAdapter()
            t.name = cut(xmlText(b, c.start, c.end, "Name"), 63)
            t.type = cut(xmlText(b, c.start, c.end, "DeviceConnectivityPortType"), 63)
            t.power = cut(xmlText(b, c.start, c.end, "Power"), 15)
            vlog("adapter \(t.name) type \(t.type) power \(t.power)\n")
            let ty = t.type.lowercased()
            if ty == "wifiembedded" || ty == "wifiaccessory" {
                t.name = wordOnly(t.name)
                return t
            }
        }
        throw LEDMError.noWifiAdapter
    }

    /// Returns false when neither payload was accepted.
    @discardableResult
    public func setPower(_ ad: WifiAdapter, _ state: String) -> Bool {
        let payloads = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><io:Adapters xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\"><io:Adapter><io:HardwareConfig><dd:Power>\(state)</dd:Power></io:HardwareConfig></io:Adapter></io:Adapters>",
            "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><io:Adapter xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\" xmlns:wifi=\"http://www.hp.com/schemas/imaging/con/wifi/2009/06/26\"><io:HardwareConfig><dd:Power>\(state)</dd:Power></io:HardwareConfig></io:Adapter>",
        ]
        for xml in payloads {
            let r = http("PUT", "\(ledmAdapters)/\(ad.name)", xml: xml, timeout: 60)
            if r.code == 200 || r.code == 204 { return true }
        }
        return false
    }

    public func scan(_ ad: WifiAdapter, max: Int = 64) throws -> [WifiNetwork] {
        let r = get("\(ledmAdapters)/\(ad.name)/WifiNetworks", timeout: 40)
        if r.code != 200 { throw LEDMError.scanFailed(r.code) }
        let b = r.body
        var p = 0
        var nets: [WifiNetwork] = []
        while nets.count < max, let (c, next) = xmlElement(b, p, b.count, "WifiNetwork") {
            p = next
            var t = WifiNetwork()
            t.ssid = unhex(xmlText(b, c.start, c.end, "SSID") ?? "")
            t.mode = wordOnly(cut(xmlText(b, c.start, c.end, "CommunicationMode"), 31))
            t.encryption = wordOnly(cut(xmlText(b, c.start, c.end, "EncryptionType"), 31))
            t.dbm = cut(xmlText(b, c.start, c.end, "dBm"), 15)
            t.strength = cut(xmlText(b, c.start, c.end, "SignalStrength"), 7)
            t.channel = cut(xmlText(b, c.start, c.end, "Channel"), 7)
            if !t.ssid.isEmpty { nets.append(t) }
        }
        return nets
    }

    /// The security words of the printer's saved network, if it has one.
    public func savedSecurity(_ ad: WifiAdapter) -> (encryption: String, auth: String)? {
        let r = get("\(ledmAdapters)/\(ad.name)/Profiles/Active", timeout: 30)
        guard r.code == 200, let (c, _) = xmlElement(r.body, 0, r.body.count, "WifiProfile") else { return nil }
        let e = wordOnly(cut(xmlText(r.body, c.start, c.end, "EncryptionType"), 31))
        let a = wordOnly(cut(xmlText(r.body, c.start, c.end, "AuthenticationMode"), 31))
        return e.isEmpty ? nil : (e, a)
    }

    /// Sends the network settings, trying each spelling of the security the
    /// printer may want until it accepts one.  Returns the attempts made; the
    /// last one succeeded when its code is 200 or 204.
    public func join(_ ad: WifiAdapter, ssid: String, mode: String, security: String,
                     password: String?) -> [JoinAttempt] {
        let kind = securityKind(security)
        let cands = kind == .open ? [(encryption: "none", auth: "open")]
            : joinCandidates(scanned: security, saved: savedSecurity(ad))
        var attempts: [JoinAttempt] = []
        for c in cands {
            let xml = kind == .open
                ? LEDMClient.profileXML(ssid: ssid, mode: mode, encryption: "none", password: nil)
                : LEDMClient.profileXML(ssid: ssid, mode: mode, encryption: c.encryption, password: password ?? "",
                                        authentication: c.auth)
            vlog("trying security \(c.encryption)/\(c.auth)\n")
            let r = http("PUT", "\(ledmAdapters)/\(ad.name)/Profiles/Active", xml: xml, timeout: 60)
            attempts.append(JoinAttempt(encryption: c.encryption, code: r.code, reason: replyReason(r.body)))
            // Only a "bad request" is worth another spelling.
            if r.code == 200 || r.code == 204 || r.code < 400 || r.code >= 500 { break }
        }
        return attempts
    }

    /// The printer's own diagnosis of its Wi-Fi connection (HPLIP's
    /// getVSACodes).  Empty when there is none or the printer has no such page.
    public func vsaCodes(_ ad: WifiAdapter) -> [VSACode] {
        let r = get("\(ledmAdapters)/\(ad.name)/VsaCodes.xml", timeout: 15)
        guard r.code == 200 else { return [] }
        let b = r.body
        var out: [VSACode] = []
        var p = 0
        while out.count < 16, let (c, next) = xmlElement(b, p, b.count, "VsaCode") {
            p = next
            let rule = wordOnly(cut(xmlText(b, c.start, c.end, "RuleNumber"), 7))
            let sev = wordOnly(cut(xmlText(b, c.start, c.end, "Severity"), 15))
            if !rule.isEmpty { out.append(VSACode(rule: rule, severity: sev)) }
        }
        return out
    }

    /// Where the printer is on the network.  Printers differ in which
    /// resource carries the live address (the adapter's Protocols, the saved
    /// profile, or DevMgmt's IOConfigDyn), so every one is read and the first
    /// usable address wins; an empty or 0.0.0.0 entry never hides a good one.
    /// If none has one, the printer's Bonjour name (HOSTNAME.local) is
    /// looked up, which also shows it is on the network.
    public func status(_ ad: WifiAdapter, lookUpName: Bool = true) -> WifiStatus {
        var st = WifiStatus()
        func take(_ b: [UInt8], _ source: String) {
            guard !usableIP(st.ip), let ip = firstLeaf(b, ["IPv4Address", "IPAddress"], usableIP) else { return }
            st.ip = ip
            st.ipSource = source
            st.mask = firstLeaf(b, ["SubnetMask"], { !$0.isEmpty && $0 != "0.0.0.0" }) ?? ""
            st.gateway = firstLeaf(b, ["DefaultGateway"], { !$0.isEmpty && $0 != "0.0.0.0" }) ?? ""
            st.method = firstLeaf(b, ["ConfigMethod", "IPConfigMethod"], { !$0.isEmpty }) ?? ""
        }
        var r = get("\(ledmAdapters)/\(ad.name)/Profiles/Active", timeout: 30)
        let profile = r.code == 200 ? r.body : []
        if let (c, _) = xmlElement(profile, 0, profile.count, "WifiProfile") {
            if let s = xmlText(profile, c.start, c.end, "SSID") { st.ssid = unhex(s) }
            st.encryption = wordOnly(cut(xmlText(profile, c.start, c.end, "EncryptionType"), 31))
            st.auth = wordOnly(cut(xmlText(profile, c.start, c.end, "AuthenticationMode"), 31))
        }
        r = get("\(ledmAdapters)/\(ad.name)/Protocols", timeout: 30)
        if r.code == 200 { take(r.body, "Protocols") }
        take(profile, "Profiles/Active")
        if !usableIP(st.ip) {
            r = get("/DevMgmt/IOConfigDyn.xml", timeout: 30)
            if r.code == 200 { take(r.body, "IOConfigDyn") }
        }
        r = get("/IoMgmt/IoConfig.xml", timeout: 30)
        if r.code == 200 {
            st.host = cut(firstLeaf(r.body, ["Hostname", "HostName"], { !$0.isEmpty }), 99)
        }
        if !usableIP(st.ip) && lookUpName && !st.host.isEmpty, let ip = lookUpIPv4("\(st.host).local") {
            st.ip = ip
            st.ipSource = "Bonjour"
        }
        return st
    }

    /// The Profiles/Active body for joining a network.  `password` is nil
    /// for an open network.
    public static func profileXML(ssid: String, mode: String, encryption: String, password: String?,
                                  authentication: String? = nil) -> String {
        let head = "<io:Profile xmlns:io=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30\" "
            + "xmlns:dd=\"http://www.hp.com/schemas/imaging/con/dictionaries/1.0/\" "
            + "xmlns:wifi=\"http://www.hp.com/schemas/imaging/con/wifi/2009/06/26\" "
            + "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" "
            + "xsi:schemaLocation=\"http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30 ../../schemas/IoMgmt.xsd "
            + "http://www.hp.com/schemas/imaging/con/dictionaries/1.0/ ../../schemas/dd/DataDictionaryMasterLEDM.xsd\">"
            + "<io:AdapterProfile><io:WifiProfile><wifi:SSID>\(tohex(ssid))</wifi:SSID>"
            + "<wifi:CommunicationMode>\(mode)</wifi:CommunicationMode>"
        guard let pw = password else {
            return head + "<wifi:EncryptionType>none</wifi:EncryptionType>"
                + "<wifi:AuthenticationMode>open</wifi:AuthenticationMode>"
                + "</io:WifiProfile></io:AdapterProfile></io:Profile>"
        }
        let key = "<io:KeyInfo><io:WpaPassPhraseInfo><wifi:RsnEncryption>AESOrTKIP</wifi:RsnEncryption>"
            + "<wifi:RsnAuthorization>autoWPA</wifi:RsnAuthorization><wifi:PassPhrase>\(tohex(pw))</wifi:PassPhrase>"
            + "</io:WpaPassPhraseInfo></io:KeyInfo>"
        return head + "<wifi:EncryptionType>\(encryption)</wifi:EncryptionType>"
            + "<wifi:AuthenticationMode>\(authentication ?? encryption)</wifi:AuthenticationMode>\(key)"
            + "</io:WifiProfile></io:AdapterProfile></io:Profile>"
    }
}

/// The text of the first leaf element, anywhere in `b`, whose local name is
/// one of `names` (any case) and whose text passes `ok`.
public func firstLeaf(_ b: [UInt8], _ names: [String], _ ok: (String) -> Bool) -> String? {
    let want = Set(names.map { $0.lowercased() })
    var p = 0
    while let lt = b[p...].firstIndex(of: 60) {          // "<"
        var q = lt + 1
        p = q
        if q < b.count && (b[q] == 47 || b[q] == 63 || b[q] == 33) { continue }
        let name = q
        while q < b.count && !isSpace(b[q]) && b[q] != 62 && b[q] != 47 { q += 1 }
        let colon = b[name..<q].firstIndex(of: 58)
        let local = String(decoding: b[(colon.map { $0 + 1 } ?? name)..<q], as: UTF8.self).lowercased()
        guard want.contains(local), let gt = b[q...].firstIndex(of: 62), b[gt - 1] != 47 else { continue }
        let stop = b[(gt + 1)...].firstIndex(of: 60) ?? b.count
        let text = String(decoding: b[(gt + 1)..<min(stop, gt + 1 + 100)], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if ok(text) { return text }
    }
    return nil
}

/// Looks a name up (HOSTNAME.local goes to Bonjour on macOS); IPv4 only.
public func lookUpIPv4(_ name: String) -> String? {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    #if canImport(Glibc)
    hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    #else
    hints.ai_socktype = SOCK_STREAM
    #endif
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(name, nil, &hints, &res) == 0, let first = res else { return nil }
    defer { freeaddrinfo(res) }
    var host = [CChar](repeating: 0, count: 64)
    guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &host, socklen_t(host.count),
                      nil, 0, NI_NUMERICHOST) == 0 else { return nil }
    let ip = String(cString: host)
    return usableIP(ip) ? ip : nil
}

public func usableIP(_ ip: String) -> Bool {
    !ip.isEmpty && ip != "0.0.0.0" && !ip.hasPrefix("169.254.") && ip != "::"
}
