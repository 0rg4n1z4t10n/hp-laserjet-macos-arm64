// SPDX-License-Identifier: Apache-2.0
// hpjbig-wifi: set up the Wi-Fi of an HP LaserJet Pro P1102w (and the other
// P110x "w" models, and the M1217nfw/M1218nfs MFPs) from a Mac, over the USB
// cable, the way HP's old setup tools did.  Swift version of
// src/hpjbig-wifi.c, with the same commands, options and output.
//
//   hpjbig-wifi list                      printers on USB and their interfaces
//   hpjbig-wifi status                    Wi-Fi adapter, network and address
//   hpjbig-wifi scan                      networks the printer can see
//   hpjbig-wifi join SSID [--wait N]      join a network (asks for the password)
//
// Copyright (C) 2026 hpjbig contributors.

import Darwin
import Foundation
import HPJBIGCore
import HPJBIGGPL
import HPJBIGWifi

setvbuf(stdout, nil, _IOLBF, 0)

func warn(_ s: String) {
    FileHandle.standardError.write(Data("hpjbig-wifi: \(s)\n".utf8))
}

func die(_ s: String) -> Never {
    warn(s)
    exit(1)
}

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: hpjbig-wifi [options] list | status | scan | join NETWORK
      list            HP printers on USB and their interfaces (--all: every USB device)
      status          the printer's Wi-Fi network and address
      scan            networks the printer can see
      join NETWORK    join a network; asks for its password
    options:
      --host ADDR[:PORT]   use the printer's web server on the network instead of USB
      --pid 0xNNNN         pick the USB product id (default: any HP printer)
      --security wpa|wep|none   skip the scan that finds this
      --password-stdin     read the password from standard input
      --wait SECONDS       after join, wait for an address (default 120)
      -v                   show the HTTP requests (never the password)

    """.utf8))
    exit(2)
}

/// strtol(s, NULL, 0): decimal, 0x hex or 0 octal.
func parseInt(_ s: String) -> Int {
    var t = Substring(s)
    var neg = false
    if t.hasPrefix("-") { neg = true; t = t.dropFirst() } else if t.hasPrefix("+") { t = t.dropFirst() }
    var radix = 10
    if t.hasPrefix("0x") || t.hasPrefix("0X") { radix = 16; t = t.dropFirst(2) }
    else if t.hasPrefix("0") && t.count > 1 { radix = 8; t = t.dropFirst() }
    let digits = t.prefix(while: { Int(String($0), radix: radix) != nil })
    let v = Int(digits, radix: radix) ?? 0
    return neg ? -v : v
}

/// C atoi().
func atoiC(_ s: String) -> Int {
    var t = Substring(s).drop(while: { $0 == " " || $0 == "\t" })
    var neg = false
    if t.hasPrefix("-") { neg = true; t = t.dropFirst() } else if t.hasPrefix("+") { t = t.dropFirst() }
    let v = Int(t.prefix(while: { $0.isASCII && $0.isNumber }).prefix(18)) ?? 0
    return neg ? -v : v
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? s : s + String(repeating: " ", count: n - s.count)
}

// MARK: commands

func cmdList(pid: Int, all: Bool) -> Int32 {
    if walkHP(pid: pid, print: true, allDevices: all) == 0 {
        print("No HP printer found on USB." + (all ? "" : "  'hpjbig-wifi list --all' shows every USB device."))
        return 1
    }
    return 0
}

func adapter(_ c: LEDMClient) -> WifiAdapter? {
    do {
        return try c.findWifiAdapter()
    } catch {
        warn("\(error)")
        return nil
    }
}

func powerOn(_ c: LEDMClient, _ ad: WifiAdapter) {
    if ad.power.lowercased() != "on" && !c.setPower(ad, "on") {
        warn("could not turn the Wi-Fi radio on; trying anyway")
    }
}

func cmdStatus(_ c: LEDMClient) -> Int32 {
    guard let ad = adapter(c) else { return 1 }
    let st = c.status(ad)
    print("Printer:       \(c.transport.whereDescription)")
    print("Wi-Fi adapter: \(ad.name) (radio \(ad.power.isEmpty ? "state unknown" : ad.power))")
    print("Network:       \(st.ssid.isEmpty ? "(none)" : st.ssid)"
          + (st.ssid.isEmpty ? "" : usableIP(st.ip) ? " (connected)" : " (saved, not connected)"))
    let how = st.ipSource == "Bonjour" ? "found by its network name" : st.method
    print("IP address:    \(st.ip.isEmpty ? "(none)" : st.ip)\(how.isEmpty ? "" : " (\(how))")")
    if !st.gateway.isEmpty { print("Router:        \(st.gateway)") }
    if !st.host.isEmpty { print("Host name:     \(st.host)") }
    if !st.ssid.isEmpty && !st.encryption.isEmpty {
        print("Security:      \(st.encryption)" + (st.auth.isEmpty || st.auth == st.encryption ? "" : " / \(st.auth)"))
    }
    if !usableIP(st.ip) { printVSA(c.vsaCodes(ad)) }
    return 0
}

/// What the printer itself says about its Wi-Fi connection.
func printVSA(_ codes: [VSACode]) {
    for (n, v) in codes.enumerated() {
        print((n == 0 ? "Printer says:  " : "               ") + v.message)
    }
}

func cmdScan(_ c: LEDMClient) -> Int32 {
    guard let ad = adapter(c) else { return 1 }
    powerOn(c, ad)
    let nets: [WifiNetwork]
    do {
        nets = try c.scan(ad).sorted { atoiC($0.strength) > atoiC($1.strength) }
    } catch {
        warn("\(error)")
        return 1
    }
    print("\(pad("NETWORK", 32))  \(pad("SIGNAL", 8))  \(pad("SECURITY", 10))  CHANNEL")
    for n in nets {
        print("\(pad(n.ssid, 32))  \(pad(n.strength.isEmpty ? "?" : n.strength, 8))  "
              + "\(pad(n.encryption.isEmpty ? "?" : n.encryption, 10))  \(n.channel)")
    }
    if nets.isEmpty { print("(the printer sees no networks; is it near the router?)") }
    print("The 2.4 GHz band only: these printers cannot see 5 GHz networks.")
    return 0
}

func readPassword(ssid: String, fromStdin: Bool) -> String {
    if fromStdin {
        guard let line = readLine(strippingNewline: true) else { die("no password on stdin") }
        let b = Array(line.utf8).prefix(254).prefix(while: { $0 != 13 && $0 != 10 })
        return String(decoding: b, as: UTF8.self)
    }
    var buf = [CChar](repeating: 0, count: 256)
    guard readpassphrase("Password for \(ssid): ", &buf, buf.count, RPP_REQUIRE_TTY) != nil else {
        die("could not read the password")
    }
    defer { for i in buf.indices { buf[i] = 0 } }
    return String(cString: buf)
}

func cmdJoin(_ c: LEDMClient, ssid: String, security: String?, passwordStdin: Bool, wait: Int) -> Int32 {
    guard let ad = adapter(c) else { return 1 }
    powerOn(c, ad)

    var mode = "infrastructure"
    var enc = ""
    if let s = security {
        enc = String(s.prefix(31))
    } else {
        let nets = try? c.scan(ad)
        guard let n = nets?.first(where: { $0.ssid == ssid }) else {
            die("the printer cannot see a network called \"\(ssid)\".  Check the name with 'hpjbig-wifi scan' "
                + "(2.4 GHz only), or give its security with --security wpa|wep|none.")
        }
        enc = n.encryption
        if !n.mode.isEmpty { mode = n.mode }
    }
    enc = wordOnly(enc)
    if enc.isEmpty { enc = "wpa" }

    var pw: String? = nil
    if securityKind(enc) != .open {
        let p = readPassword(ssid: ssid, fromStdin: passwordStdin)
        let l = p.utf8.count
        if securityKind(enc) == .wpa && (l < 8 || l > 63) { die("a WPA password has 8 to 63 characters") }
        pw = p
    }
    let attempts = c.join(ad, ssid: ssid, mode: mode, security: enc, password: pw)
    pw = nil
    guard let last = attempts.last, last.code == 200 || last.code == 204 else {
        warn("the printer refused the network settings for \"\(ssid)\":")
        for t in attempts {
            FileHandle.standardError.write(Data(("  security \(t.encryption): HTTP \(t.code)"
                + (t.reason.isEmpty ? "" : " (\(t.reason))") + "\n").utf8))
        }
        FileHandle.standardError.write(Data(("Check the password.  'hpjbig-wifi -vv join NETWORK' shows the "
            + "printer's full replies (never the password).\n").utf8))
        return 1
    }
    print("The printer accepted the settings for \"\(ssid)\" (security \(last.encryption)) and is joining it.")
    if wait <= 0 {
        print("Run 'hpjbig-wifi status' in a minute to see its address.")
        return 0
    }
    print("Waiting up to \(wait) seconds for it to connect (it can take 2 minutes)...")
    // Time is wall-clock: each round's requests (and a Bonjour lookup that
    // finds nothing) take seconds of their own.
    let t0 = Date()
    var t = 0, said = 0
    var blockedBefore: [VSACode] = []
    while t < wait {
        sleep(5)
        t = Int(Date().timeIntervalSince(t0))
        let st = c.status(ad)
        if usableIP(st.ip) && st.ssid == ssid {
            print("Joined.  IP address: \(st.ip)")
            print("Add it in System Settings > Printers & Scanners > Add Printer > IP, address \(st.ip),\n"
                  + "protocol \"HP Jetdirect - Socket\", then choose your model's \"..., hpjbig\" driver\n"
                  + "(for a P1102w: \"HP LaserJet Professional P1102w, hpjbig\").")
            return 0
        }
        // Stop early when the printer says twice in a row that it can't
        // connect with these settings (a wrong password, for one).
        let blocked = t >= 15 ? c.vsaCodes(ad).filter { $0.blocksJoining } : []
        if !blocked.isEmpty && blocked == blockedBefore {
            print("The printer could not connect to \"\(ssid)\":")
            printVSA(blocked)
            return 2
        }
        blockedBefore = blocked
        if t / 30 > said { said = t / 30; print("  still waiting (\(t) s)...") }
    }
    print("The printer has not connected to \"\(ssid)\" after \(wait) seconds.")
    printVSA(c.vsaCodes(ad))
    print("Check the password and run 'hpjbig-wifi status' again in a minute.")
    return 2
}

// MARK: main

var host: String? = nil, security: String? = nil, command: String? = nil, ssid: String? = nil
var pid = -1, passwordStdin = false, wait = 120, verbose = 0, listAll = false
var argv = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < argv.count {
    let a = argv[i]
    let hasNext = i + 1 < argv.count
    if a == "--host" && hasNext { i += 1; host = argv[i] }
    else if a == "--pid" && hasNext { i += 1; pid = parseInt(argv[i]) }
    else if a == "--security" && hasNext { i += 1; security = argv[i] }
    else if a == "--password-stdin" { passwordStdin = true }
    else if a == "--wait" && hasNext { i += 1; wait = atoiC(argv[i]) }
    else if a == "--all" { listAll = true }
    else if a == "-v" { verbose += 1 }
    else if a == "-vv" { verbose += 2 }
    else if a == "-h" || a == "--help" { usage() }
    else if a.hasPrefix("-") { usage() }
    else if command == nil { command = a }
    else if ssid == nil { ssid = a }
    else { usage() }
    i += 1
}
guard let cmd = command else { usage() }
if let s = security, !["wpa", "wep", "none"].contains(s.lowercased()) { usage() }
if cmd == "list" { exit(cmdList(pid: pid, all: listAll)) }

let transport: LEDMTransport
if let h = host {
    transport = TCPTransport(spec: h)
} else {
    do { transport = try USBTransport(pid: pid, verbose: verbose) } catch { die("\(error)") }
}
let client = LEDMClient(transport: transport)
client.verbose = verbose
let rc: Int32
switch cmd {
case "status": rc = cmdStatus(client)
case "scan": rc = cmdScan(client)
case "join" where ssid != nil:
    rc = cmdJoin(client, ssid: ssid!, security: security, passwordStdin: passwordStdin, wait: wait)
default: usage()
}
exit(rc)
