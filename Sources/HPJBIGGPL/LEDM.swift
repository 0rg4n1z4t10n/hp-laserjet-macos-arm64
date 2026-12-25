// SPDX-License-Identifier: GPL-2.0-or-later
// HP's "LEDM" settings interface: the Wi-Fi setup of the LaserJet Pro
// P1100w series and similar printers.  The requests and XML follow HPLIP's
// base/LedmWifi.py (copyright HP Development Company, L.P.;
// GPL-2.0-or-later).

import Foundation
import HPJBIGCore

public let ledmAdapters = "/IoMgmt/Adapters"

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
