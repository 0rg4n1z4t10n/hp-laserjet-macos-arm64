// hpjbig-firmwared - send firmware to HP LaserJet P1005/P1006/P1007/P1008/
// P1009/P1505.
//
// These printers keep no firmware of their own: it has to be sent every time
// they are switched on.  launchd starts this program when one of them
// appears on USB (an IOKit matching event, see the LaunchDaemon plist) and
// once at boot.  It asks the CUPS usb backend for the attached printers; any
// supported model whose IEEE 1284 device ID has no FWVER field gets its
// firmware, sent through the same usb backend that CUPS prints with.
//
// Swift version of src/hpjbig-firmwared.c.
// Copyright (c) 2026 the hp-laserjet-macos-arm64 authors.
// GNU General Public License version 2 or later; see COPYING.

import Darwin
import Dispatch
import Foundation
import HPJBIGCore
import XPC

let prefix = "/Library/Printers/hpjbig"
let firmwareDir = prefix + "/firmware"
let getFirmware = prefix + "/bin/hpjbig-get-firmware"
let usbBackend = "/usr/libexec/cups/backend/usb"
let scanDelay = 3       // let the printer settle after it appears
let idleExit = 120      // launchd starts us again on the next event

var fetched = false     // hpjbig-get-firmware already tried

func log(_ text: String) {
    var now = time(nil)
    var tmv = tm()
    localtime_r(&now, &tmv)
    var buf = [CChar](repeating: 0, count: 32)
    strftime(&buf, buf.count, "%Y-%m-%d %H:%M:%S", &tmv)
    FileHandle.standardError.write(Data("\(String(cString: buf)) hpjbig-firmwared: \(text)\n".utf8))
}

/// Runs a program with stdin from /dev/null, optionally with DEVICE_URI set
/// and stdout to a file, and returns its exit status.
@discardableResult
func run(_ argv: [String], deviceURI: String? = nil, stdoutPath: String? = nil) -> Int32 {
    var env = ProcessInfo.processInfo.environment
    if let uri = deviceURI { env["DEVICE_URI"] = uri }
    var fa: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    if let p = stdoutPath {
        posix_spawn_file_actions_addopen(&fa, 1, p, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    }
    let cargv = argv.map { strdup($0) } + [nil]
    let cenv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        cargv.forEach { free($0) }
        cenv.forEach { free($0) }
    }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, argv[0], &fa, nil, cargv, cenv)
    if rc != 0 {
        log("cannot run \(argv[0]): \(String(cString: strerror(rc)))")
        return -1
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    // WIFEXITED / WEXITSTATUS
    return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128
}

func sendFirmware(uri: String, firmware: String) {
    let path = firmwareDir + "/" + firmware
    let fm = FileManager.default
    if !fm.fileExists(atPath: path) && !fetched {
        fetched = true
        log("\(path) is missing; running hpjbig-get-firmware")
        let rc = run([getFirmware])
        if rc != 0 { log("hpjbig-get-firmware failed (exit \(rc))") }
    }
    guard let attrs = try? fm.attributesOfItem(atPath: path),
          let size = attrs[.size] as? NSNumber else {
        log("cannot send firmware to \(uri): \(path) is missing (run 'sudo \(getFirmware)')")
        return
    }
    log("sending \(firmware) (\(size) bytes) to \(uri)")
    let rc = run([usbBackend, "1", "root", "hpjbig-firmware", "1", "", path], deviceURI: uri)
    log("usb backend finished with status \(rc)")
}

func scan() {
    var template = Array("/tmp/hpjbig-firmwared.XXXXXX".utf8CString)
    let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
    if fd < 0 {
        log("mkstemp: \(String(cString: strerror(errno)))")
        return
    }
    close(fd)
    let tmp = String(cString: template)
    run([usbBackend], stdoutPath: tmp)
    let data = FileManager.default.contents(atPath: tmp)
    unlink(tmp)
    guard let data = data else { return }

    var found = 0
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        guard let dev = BackendDevice(line: String(line)),
              let fw = FirmwareModels.firmware(forDeviceID: dev.deviceID) else { continue }
        found += 1
        if dev.deviceID.contains("FWVER") {
            log("\(dev.uri) already has its firmware")
            continue
        }
        sendFirmware(uri: dev.uri, firmware: fw)
    }
    if found == 0 { log("no printer that needs firmware is attached") }
}

let args = CommandLine.arguments
if args.count > 1 && args[1] == "--scan" {   // manual one-shot
    scan()
    exit(0)
}
if args.count > 1 {
    FileHandle.standardError.write(Data("usage: \(args[0]) [--scan]\n".utf8))
    exit(2)
}

signal(SIGPIPE, SIG_IGN)
let queue = DispatchQueue.main
let idleTimer = DispatchSource.makeTimerSource(queue: queue)
let scanTimer = DispatchSource.makeTimerSource(queue: queue)

func armIdleExit() {
    idleTimer.schedule(deadline: .now() + .seconds(idleExit), repeating: .never, leeway: .seconds(1))
}

func scheduleScan() {
    scanTimer.schedule(deadline: .now() + .seconds(scanDelay), repeating: .never, leeway: .milliseconds(500))
    armIdleExit()
}

scanTimer.setEventHandler {
    scan()
    armIdleExit()
}
scanTimer.resume()
idleTimer.setEventHandler {
    log("idle, exiting")
    exit(0)
}
idleTimer.resume()

// Consume IOKit matching events so launchd does not start us again for the
// same event; each one triggers a (debounced) scan.
xpc_set_event_stream_handler("com.apple.iokit.matching", queue) { event in
    var name = "(unnamed)"
    if let p = xpc_dictionary_get_string(event, "XPCEventName") { name = String(cString: p) }
    log("USB event \(name)")
    scheduleScan()
}

log("started")
scheduleScan()
dispatchMain()
