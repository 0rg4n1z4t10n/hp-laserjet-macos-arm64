// SPDX-License-Identifier: Apache-2.0
// The two ways to reach a printer's LEDM settings: its web server on the
// network, or the vendor HTTP interface on USB (IOKit).  Shared by the
// hpjbig-wifi command and the hpjbig Printer Utility app.

import Darwin
import Foundation
import HPJBIGCore
import IOKit
import IOKit.usb

public let hpVendor = 0x03f0

/// Where the transports report problems that are not errors (a failed
/// read, a refused connection).  The command line tool prints them; the
/// app keeps them for its log.
public var transportWarn: (String) -> Void = { s in
    FileHandle.standardError.write(Data("hpjbig-wifi: \(s)\n".utf8))
}

func warn(_ s: String) { transportWarn(s) }

/// Why the USB settings interface could not be opened.  `description` is
/// the message the command line tool prints.
public enum TransportError: Error, CustomStringConvertible {
    case noPrinter
    case noSettingsInterface
    case cannotReach(String)
    case busy

    public var description: String {
        switch self {
        case .noPrinter:
            return "no HP printer found on USB.  Connect the printer with a USB cable and turn it on; "
                + "'hpjbig-wifi list --all' shows every USB device."
        case .noSettingsInterface:
            return "the HP printer on USB has no settings interface; this tool works with the LaserJet Pro P1100w "
                + "series and other models HP set up over USB.  'hpjbig-wifi list' shows what it has."
        case let .cannotReach(s): return s
        case .busy:
            return "another program is using the printer's settings interface.  Quit HP or other printer utilities and try again."
        }
    }
}

// MARK: TCP

public final class TCPTransport: LEDMTransport {
    public let host: String
    public let port: String
    public var whereDescription: String { "\(host):\(port) (network)" }

    /// "ADDR" or "ADDR:PORT" (an address with more than one colon is IPv6
    /// with no port).
    public init(spec: String) {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 && !parts[1].contains("]") {
            host = String(parts[0].prefix(99))
            port = String(parts[1].prefix(7))
        } else {
            host = String(spec.prefix(99))
            port = "80"
        }
    }

    public func exchange(_ request: [UInt8], timeout: Int) -> [UInt8]? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var ai: UnsafeMutablePointer<addrinfo>? = nil
        let e = getaddrinfo(host, port, &hints, &ai)
        if e != 0 {
            warn("\(host): \(String(cString: gai_strerror(e)))")
            return nil
        }
        defer { freeaddrinfo(ai) }
        var fd: Int32 = -1
        var a = ai
        while let cur = a {
            fd = socket(cur.pointee.ai_family, cur.pointee.ai_socktype, cur.pointee.ai_protocol)
            if fd >= 0 {
                if connect(fd, cur.pointee.ai_addr, cur.pointee.ai_addrlen) == 0 { break }
                close(fd)
                fd = -1
            }
            a = cur.pointee.ai_next
        }
        if fd < 0 {
            warn("cannot connect to \(host):\(port)")
            return nil
        }
        defer { close(fd) }
        var sent = 0
        let ok: Bool = request.withUnsafeBytes { buf in
            while sent < buf.count {
                let n = write(fd, buf.baseAddress! + sent, buf.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        if !ok { return nil }
        let deadline = time(nil) + timeout
        var resp: [UInt8] = []
        var tmp = [UInt8](repeating: 0, count: 4096)
        while !replyComplete(resp) {
            let left = Int(deadline - time(nil))
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if left <= 0 || poll(&p, 1, Int32(left * 1000)) <= 0 { break }
            let n = tmp.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            resp += tmp[0..<n]
        }
        return resp.isEmpty ? nil : resp
    }
}

// MARK: USB

/// Vendor interfaces that carry LEDM HTTP, in the order HPLIP tries them.
public let ledmInterfaces: [(sub: Int, proto: Int, what: String)] = [
    (0xcc, 0x00, "LEDM"),
    (0x04, 0x01, "EWS-LEDM"),
    (0x01, 0x01, "EWS"),
    (0x02, 0x10, "Marvell EWS"),
]

// IOKit error codes are function-like C macros, which Swift does not
// import: iokit_common_err(x) is 0xe0000000 | x, iokit_usb_err(x) is
// 0xe0004000 | x.
let ioReturnExclusiveAccess = IOReturn(bitPattern: 0xe000_02c5)
let ioReturnTimeout = IOReturn(bitPattern: 0xe000_02d6)
let ioUSBTransactionTimeout = IOReturn(bitPattern: 0xe000_4051)
let ioUSBPipeStalled = IOReturn(bitPattern: 0xe000_404f)

// The IOKit plug-in UUIDs are C macros, which Swift does not import.
func uuid(_ b: [UInt8]) -> CFUUID {
    CFUUIDGetConstantUUIDWithBytes(nil, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                                   b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])!
}
// kIOUSBInterfaceUserClientTypeID  2D9786C6-9EF3-11D4-AD51-000A27052861
let usbInterfaceUserClientTypeID = uuid([0x2d, 0x97, 0x86, 0xc6, 0x9e, 0xf3, 0x11, 0xd4,
                                         0xad, 0x51, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61])
// kIOCFPlugInInterfaceID  C244E858-109C-11D4-91D4-0050E4C6426F
let cfPlugInInterfaceID = uuid([0xc2, 0x44, 0xe8, 0x58, 0x10, 0x9c, 0x11, 0xd4,
                                0x91, 0xd4, 0x00, 0x50, 0xe4, 0xc6, 0x42, 0x6f])
// kIOUSBInterfaceInterfaceID300  BCEAADDC-884D-4F27-8340-36D69FAB90F6
let usbInterfaceInterfaceID300 = uuid([0xbc, 0xea, 0xad, 0xdc, 0x88, 0x4d, 0x4f, 0x27,
                                       0x83, 0x40, 0x36, 0xd6, 0x9f, 0xab, 0x90, 0xf6])

func cfNumber(_ s: io_service_t, _ key: String) -> Int {
    guard let t = IORegistryEntryCreateCFProperty(s, key as CFString, nil, 0)?.takeRetainedValue(),
          let n = t as? NSNumber else { return -1 }
    return n.intValue
}

/// A string property of the device itself, under its current name or the
/// older one ("kUSBProductString", then "USB Product Name").
func cfString(_ s: io_service_t, _ key: String, _ oldKey: String) -> String {
    for k in [key, oldKey] {
        if let t = IORegistryEntryCreateCFProperty(s, k as CFString, nil, 0)?.takeRetainedValue(),
           let v = t as? String, !v.isEmpty {
            return String(decoding: Array(v.utf8).prefix(127), as: UTF8.self)
        }
    }
    return ""
}

public func productName(_ d: io_service_t) -> String { cfString(d, "kUSBProductString", "USB Product Name") }
public func serialNumber(_ d: io_service_t) -> String {
    let s = cfString(d, "kUSBSerialNumberString", "USB Serial Number")
    return String(decoding: Array(s.utf8).prefix(63), as: UTF8.self)
}

/// Walks HP USB devices; calls `fn` for each LEDM interface (index into
/// `ledmInterfaces`), and prints them when `print` is set.  `fn` returns
/// true to stop.  Returns the number of HP devices seen.
///
/// Every USB device is listed and the HP ones picked by their idVendor
/// property: IOKit's USB matching does not accept idVendor on its own as a
/// matching key, so a match on it finds nothing.  With `allDevices`, the
/// other USB devices are printed too (for 'list --all').
@discardableResult
public func walkHP(pid wantPID: Int, print: Bool, allDevices: Bool = false,
            _ fn: ((io_service_t, io_service_t, Int) -> Bool)? = nil) -> Int {
    var it: io_iterator_t = 0
    if IOServiceGetMatchingServices(mach_port_t(0), IOServiceMatching("IOUSBHostDevice"), &it) != KERN_SUCCESS {
        return 0
    }
    defer { IOObjectRelease(it) }
    var seen = 0
    var stop = false
    while !stop {
        let dev = IOIteratorNext(it)
        if dev == 0 { break }
        defer { IOObjectRelease(dev) }
        let vid = cfNumber(dev, "idVendor"), pid = cfNumber(dev, "idProduct")
        let name = productName(dev)
        if vid != hpVendor {
            if allDevices {
                Swift.print("(not HP) \(name.isEmpty ? "USB device" : name) (USB "
                            + String(format: "%04x:%04x", vid & 0xffff, pid & 0xffff) + ")")
            }
            continue
        }
        if wantPID >= 0 && pid != wantPID { continue }
        let serial = serialNumber(dev)
        seen += 1
        if print {
            Swift.print("\(name.isEmpty ? "HP device" : name) (USB 03f0:\(String(format: "%04x", pid)), "
                        + "serial \(serial.isEmpty ? "?" : serial))")
        }
        // The interfaces hang below the device, directly or under the driver
        // that configured it, so look at every level below it.
        var kids: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(dev, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &kids) == KERN_SUCCESS else { continue }
        defer { IOObjectRelease(kids) }
        while !stop {
            let k = IOIteratorNext(kids)
            if k == 0 { break }
            defer { IOObjectRelease(k) }
            guard IOObjectConformsTo(k, "IOUSBHostInterface") != 0 else { continue }
            let cl = cfNumber(k, "bInterfaceClass"), sc = cfNumber(k, "bInterfaceSubClass")
            let pr = cfNumber(k, "bInterfaceProtocol"), num = cfNumber(k, "bInterfaceNumber")
            var which = -1
            if cl == 0xff {
                for (i, l) in ledmInterfaces.enumerated() where l.sub == sc && l.proto == pr { which = i }
            }
            if print {
                Swift.print("   interface \(num): class \(String(format: "%02x/%02x/%02x", cl, sc, pr))"
                            + (cl == 7 ? "  printer" : "") + (which >= 0 ? "  settings (HTTP)" : ""))
            }
            if let fn = fn, which >= 0 { stop = fn(dev, k, which) }
        }
    }
    return seen
}

typealias USBInterface = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface300>?>

public final class USBTransport: LEDMTransport {
    let intf: USBInterface
    var pipeIn: UInt8 = 0
    var pipeOut: UInt8 = 0
    public let whereDescription: String
    let verbose: Int

    /// The HP printer on USB with a settings interface; with `serial`, only
    /// the one with that USB serial number (from a CUPS usb:// URI).
    public init(pid: Int, verbose: Int, serial: String? = nil) throws {
        self.verbose = verbose
        var picked: io_service_t = 0
        var pickedWhich = 99
        var pickedName = ""
        let seen = walkHP(pid: pid, print: false) { dev, intf, which in
            if let want = serial, !want.isEmpty, serialNumber(dev) != want { return false }
            if picked != 0 && which >= pickedWhich { return false }   // keep the preferred kind
            if picked != 0 { IOObjectRelease(picked) }
            IOObjectRetain(intf)
            picked = intf
            pickedWhich = which
            pickedName = productName(dev)
            return false
        }
        if picked == 0 {
            throw seen == 0 ? TransportError.noPrinter : TransportError.noSettingsInterface
        }
        var plug: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>? = nil
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(picked, usbInterfaceUserClientTypeID,
                                                   cfPlugInInterfaceID, &plug, &score)
        IOObjectRelease(picked)
        guard kr == KERN_SUCCESS, let plug = plug, let plugIf = plug.pointee else {
            throw TransportError.cannotReach("cannot reach the printer's USB interface (0x\(String(kr, radix: 16)))")
        }
        var raw: LPVOID? = nil
        _ = plugIf.pointee.QueryInterface(plug, CFUUIDGetUUIDBytes(usbInterfaceInterfaceID300), &raw)
        _ = plugIf.pointee.Release(plug)
        guard let raw = raw else { throw TransportError.cannotReach("cannot use the printer's USB interface") }
        intf = raw.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface300>?.self)
        let ifc = intf.pointee!.pointee
        let r = ifc.USBInterfaceOpen(intf)
        if r == ioReturnExclusiveAccess {
            _ = ifc.Release(intf)
            throw TransportError.busy
        }
        if r != kIOReturnSuccess {
            _ = ifc.Release(intf)
            throw TransportError.cannotReach("cannot open the printer's USB interface (0x\(String(UInt32(bitPattern: r), radix: 16)))")
        }
        var neps: UInt8 = 0
        _ = ifc.GetNumEndpoints(intf, &neps)
        if neps > 0 {
            for i in 1...neps {
                var dir: UInt8 = 0, num: UInt8 = 0, type: UInt8 = 0, interval: UInt8 = 0
                var maxp: UInt16 = 0
                if ifc.GetPipeProperties(intf, i, &dir, &num, &type, &maxp, &interval) != kIOReturnSuccess { continue }
                if type != UInt8(kUSBBulk) { continue }
                if dir == UInt8(kUSBIn) && pipeIn == 0 { pipeIn = i }
                if dir == UInt8(kUSBOut) && pipeOut == 0 { pipeOut = i }
            }
        }
        if pipeIn == 0 || pipeOut == 0 {
            _ = ifc.USBInterfaceClose(intf)
            _ = ifc.Release(intf)
            throw TransportError.cannotReach("the printer's settings interface has no bulk pipes")
        }
        whereDescription = "\(pickedName.isEmpty ? "HP printer" : pickedName) (USB, \(ledmInterfaces[pickedWhich].what) interface)"
        drain()
    }

    deinit {
        let ifc = intf.pointee!.pointee
        _ = ifc.USBInterfaceClose(intf)
        _ = ifc.Release(intf)
    }

    /// Throws away anything left over from an earlier session.
    func drain() {
        let ifc = intf.pointee!.pointee
        var tmp = [UInt8](repeating: 0, count: 1024)
        for _ in 0..<16 {
            var n = UInt32(tmp.count)
            let r = tmp.withUnsafeMutableBytes { ifc.ReadPipeTO(intf, pipeIn, $0.baseAddress, &n, 300, 300) }
            if r != kIOReturnSuccess || n == 0 { break }
            if verbose > 0 { FileHandle.standardError.write(Data("(discarded \(n) stale bytes)\n".utf8)) }
        }
    }

    public func exchange(_ request: [UInt8], timeout: Int) -> [UInt8]? {
        let ifc = intf.pointee!.pointee
        var req = request
        var r = req.withUnsafeMutableBytes {
            ifc.WritePipeTO(intf, pipeOut, $0.baseAddress, UInt32($0.count), 2000, 10000)
        }
        if r != kIOReturnSuccess {
            warn("USB write failed (0x\(String(UInt32(bitPattern: r), radix: 16)))")
            return nil
        }
        let deadline = time(nil) + timeout
        var resp: [UInt8] = []
        var tmp = [UInt8](repeating: 0, count: 16384)
        while !replyComplete(resp) && time(nil) < deadline {
            var n = UInt32(tmp.count)
            r = tmp.withUnsafeMutableBytes { ifc.ReadPipeTO(intf, pipeIn, $0.baseAddress, &n, 2000, 4000) }
            if r == ioUSBTransactionTimeout || r == ioReturnTimeout { continue }   // still working
            if r == ioUSBPipeStalled { _ = ifc.ClearPipeStallBothEnds(intf, pipeIn) }
            if r != kIOReturnSuccess {
                warn("USB read failed (0x\(String(UInt32(bitPattern: r), radix: 16)))")
                break
            }
            if n > 0 { resp += tmp[0..<Int(n)] }
        }
        return resp.isEmpty ? nil : resp
    }
}

/// The way to reach a printer's settings for its CUPS device URI: the USB
/// printer with that serial number, or port 80 at the URI's host.  Nil for
/// URIs that name no address (dnssd:// and the like).
public func transport(forDeviceURI uri: String) throws -> LEDMTransport? {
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
        return nil
    }
}
