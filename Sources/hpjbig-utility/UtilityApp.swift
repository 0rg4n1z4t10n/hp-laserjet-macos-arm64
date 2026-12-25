// SPDX-License-Identifier: Apache-2.0
// hpjbig Printer Utility: sets up the Wi-Fi of an HP LaserJet Pro P1102w
// (and the other P110x "w" models, the M1217nfw and the M1218nfs) in a
// window, over the USB cable or the printer's network address, the way
// HP's LaserJet Professional Utility did.  Printers & Scanners opens it
// from Options & Supplies > Utility (the PPDs' *APPrinterUtilityPath).
//
// Copyright (C) 2026 hpjbig contributors.

import AppKit
import Combine
import HPJBIGCore
import SwiftUI

@main
struct UtilityApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("hpjbig Printer Utility") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let events = LaunchEvents()

    func applicationWillFinishLaunching(_ notification: Notification) {
        _ = LaunchInfo.shared
        events.install()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @StateObject private var model = WifiModel()
    @ObservedObject private var launch = LaunchInfo.shared
    @State private var selection: NetworkRow.ID? = nil
    @State private var joining: NetworkRow? = nil
    @State private var otherNetwork = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            connectionBox
            statusBox
            networksBox
            if let busy = model.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).foregroundStyle(.secondary)
                }
            }
            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let ip = model.joined {
                joinedBox(ip)
            }
            Text("These printers use the 2.4 GHz band only, so 5 GHz networks don't show up.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { model.start(hints: launch.hints) }
        .onReceive(launch.$hints.dropFirst()) { hints in model.open(hints: hints) }
        .sheet(item: $joining) { net in
            JoinSheet(network: net) { password in
                joining = nil
                model.join(ssid: net.ssid, security: net.security, mode: net.mode, password: password)
            } cancel: { joining = nil }
        }
        .sheet(isPresented: $otherNetwork) {
            OtherNetworkSheet { row, password in
                otherNetwork = false
                model.join(ssid: row.ssid, security: row.security, mode: row.mode, password: password)
            } cancel: { otherNetwork = false }
        }
    }

    private var connectionBox: some View {
        GroupBox {
            HStack {
                Picker("Printer", selection: $model.target) {
                    ForEach(model.queues) { q in Text(q.label).tag("q:" + q.name) }
                    if !model.queues.isEmpty { Divider() }
                    Text("Any HP printer on USB").tag("usb")
                    Text("Printer at an address").tag("address")
                }
                .fixedSize()
                .onChange(of: model.target) { t in
                    model.networks = []
                    model.scanned = false
                    model.joined = nil
                    if t != "address" { model.refreshAndScan() }
                }
                if model.target == "address" {
                    TextField("Printer address", text: $model.address)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.refreshAndScan() }
                }
                Spacer()
                Button("Refresh") { model.refreshAndScan() }
                    .disabled(model.busy != nil)
            }
            .padding(4)
        }
    }

    private var statusBox: some View {
        GroupBox(model.currentQueue.map { "Wi-Fi settings of “\($0.label)”" } ?? "Printer") {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Connected through", value: model.printer.isEmpty ? "—" : model.printer)
                LabeledContent("Wi-Fi network", value: model.currentNetwork.isEmpty ? "None"
                    : model.currentAddress.isEmpty ? "\(model.currentNetwork) (saved, not connected)" : model.currentNetwork)
                LabeledContent("Address on Wi-Fi", value: model.currentAddress.isEmpty ? "None" : model.currentAddress)
                if !model.adapterPower.isEmpty && model.adapterPower.lowercased() != "on" {
                    LabeledContent("Wi-Fi radio", value: "Off (it's turned on when you look for networks)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
            .textSelection(.enabled)
        }
    }

    private var networksBox: some View {
        GroupBox("Networks the printer can see") {
            VStack(alignment: .leading, spacing: 8) {
                Table(model.networks, selection: $selection) {
                    TableColumn("Network", value: \.ssid)
                    TableColumn("Signal") { Text($0.signal < 0 ? "?" : "\($0.signal)") }
                        .width(60)
                    TableColumn("Security", value: \.securityLabel).width(90)
                    TableColumn("Channel", value: \.channel).width(60)
                }
                .frame(height: 200)
                .overlay {
                    if model.networks.isEmpty {
                        Text(model.scanned ? "The printer sees no networks. Is it near the router?"
                                           : "Press Look for Networks.")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("Look for Networks") { model.scan() }
                        .disabled(model.busy != nil)
                    Button("Other Network…") { otherNetwork = true }
                        .disabled(model.busy != nil)
                    Spacer()
                    Button("Join…") {
                        joining = model.networks.first { $0.id == selection }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy != nil || selection == nil)
                }
            }
            .padding(4)
        }
    }

    private func joinedBox(_ ip: String) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("The printer joined the network. Its address is \(ip).", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .textSelection(.enabled)
                Text("To print over Wi-Fi, add it in Printers & Scanners: Add Printer, then the IP tab, address "
                     + "\(ip), protocol “HP Jetdirect - Socket”, and your model's “…, hpjbig” driver.")
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Address") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ip, forType: .string)
                    }
                    Button("Open Printers & Scanners") {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.Print-Scanner-Settings.extension") {
                            NSWorkspace.shared.open(u)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }
}

struct JoinSheet: View {
    let network: NetworkRow
    let join: (String) -> Void
    let cancel: () -> Void
    @State private var password = ""

    var body: some View {
        let problem = WifiModel.passwordProblem(password, security: network.security)
        VStack(alignment: .leading, spacing: 12) {
            Text("Join “\(network.ssid)”").font(.headline)
            if network.needsPassword {
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if problem == nil { join(password) } }
                if let p = problem, !password.isEmpty {
                    Text(p).font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text("This network is open: anyone nearby can join it.").foregroundStyle(.secondary)
            }
            Text("The printer leaves the network it's on now, if any.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                Button("Join") { join(password) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onDisappear { password = "" }
    }
}

struct OtherNetworkSheet: View {
    let join: (NetworkRow, String) -> Void
    let cancel: () -> Void
    @State private var ssid = ""
    @State private var security = "wpa"
    @State private var password = ""

    var body: some View {
        let problem = ssid.isEmpty ? "Type the network's name." : WifiModel.passwordProblem(password, security: security)
        VStack(alignment: .leading, spacing: 12) {
            Text("Join a hidden network").font(.headline)
            TextField("Network name", text: $ssid).textFieldStyle(.roundedBorder)
            Picker("Security", selection: $security) {
                Text("WPA/WPA2").tag("wpa")
                Text("WEP").tag("wep")
                Text("None").tag("none")
            }
            if security != "none" {
                SecureField("Password", text: $password).textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                Button("Join") {
                    join(NetworkRow(ssid: ssid, signal: -1, security: security, channel: "", mode: ""), password)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onDisappear { password = "" }
    }
}
