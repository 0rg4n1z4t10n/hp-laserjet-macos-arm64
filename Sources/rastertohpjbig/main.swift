// SPDX-License-Identifier: Apache-2.0
// rastertohpjbig - CUPS raster filter for HP host-based JBIG LaserJets.
//
// Swift version of src/rastertohpjbig.c.  libcups is used only to read the
// raster, the PPD and the job options, and to ask the backend for the
// printer's device ID.  Everything else is in HPJBIGCore, in Swift.
//
// Copyright (C) 2026 hp-laserjet-macos-arm64 contributors

import CCups
import Foundation
import HPJBIGCore
import HPJBIGGPL

let version = ProcessInfo.processInfo.environment["HPJBIG_VERSION_OVERRIDE"] ?? hpjbigVersion
let firmwareDir = "/Library/Printers/hpjbig/firmware"

setvbuf(stderr, nil, _IONBF, 0)
_ = BackChannelStatus.present   // before the PPD or raster file can take descriptor 3
let env = ProcessInfo.processInfo.environment
let verbose = env["HPJBIG_DEBUG"] != nil

func msg(_ level: String, _ text: String) {
    FileHandle.standardError.write(Data("\(level): \(text)\n".utf8))
}

func die(_ text: String) -> Never {
    msg("ERROR", text)
    exit(1)
}

// SIGTERM sets a flag that the page loop polls.
var canceledFlag: sig_atomic_t = 0
signal(SIGTERM) { _ in canceledFlag = 1 }
signal(SIGPIPE, SIG_IGN)
func canceled() -> Bool { canceledFlag != 0 }

let out = FileHandle.standardOutput
func write(_ bytes: [UInt8]) {
    if bytes.isEmpty { return }
    bytes.withUnsafeBytes { buf in
        var p = buf.baseAddress!
        var left = buf.count
        while left > 0 {
            #if canImport(Darwin)
            let n = Darwin.write(1, p, left)
            #else
            let n = Glibc.write(1, p, left)
            #endif
            if n < 0 {
                if errno == EINTR { continue }
                die("Unable to write print data: \(String(cString: strerror(errno)))")
            }
            p += n
            left -= n
        }
    }
}

let args = CommandLine.arguments
if args.count == 2 && args[1] == "--version" {
    print("rastertohpjbig \(version)")
    exit(0)
}
if args.count < 6 || args.count > 7 {
    FileHandle.standardError.write(Data("Usage: \(args[0]) job-id user title copies options [file]\n".utf8))
    exit(1)
}

// MARK: options

var options: UnsafeMutablePointer<cups_option_t>? = nil
let numOptions = cupsParseOptions(args[5], 0, &options)
var ppd: UnsafeMutablePointer<ppd_file_t>? = nil
if let path = env["PPD"] {
    ppd = PPD_openFile(path)
    if let ppd = ppd {
        PPD_markDefaults(ppd)
        _ = PPD_markOptions(ppd, numOptions, options)
    } else {
        msg("WARNING", "Unable to open PPD file \(path)")
    }
}

func ppdAttr(_ name: String) -> String? {
    guard let ppd = ppd, let a = PPD_findAttr(ppd, name, nil), let v = a.pointee.value else { return nil }
    return String(cString: v)
}

func jobOption(_ name: String) -> String? {
    guard let v = cupsGetOption(name, numOptions, options) else { return nil }
    return String(cString: v)
}

func option(_ name: String) -> String? {
    if let v = jobOption(name) { return v }
    guard let ppd = ppd, let c = PPD_findMarkedChoice(ppd, name) else { return nil }
    return withUnsafeBytes(of: c.pointee.choice) { buf in
        String(decoding: buf.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

var settings = JobSettings()
settings.load(protocolAttr: ppdAttr("hpjbigProtocol"), firmwareAttr: ppdAttr("hpjbigFirmware"),
              halftoneAttr: ppdAttr("hpjbigHalftone"),
              jobOption: jobOption, option: option)
// How HP's filter for this model reported the printer's state.
let statusStyle = ppdAttr("hpjbigStatus").flatMap(HPStatusStyle.init(rawValue:))
    ?? HPStatusStyle.forProtocol(settings.language)
msg("DEBUG", "rastertohpjbig \(version): protocol=\(settings.language.name) status=\(statusStyle.rawValue) density=\(settings.density) "
    + "economode=\(settings.economode ? 1 : 0) media=\(settings.mediaType) source=\(settings.source)")

// MARK: firmware

/// XQX printers such as the P1005 forget their firmware at power-off and
/// need it sent from the host before the first job.
func maybeSendFirmware() {
    if !settings.sendFirmware || settings.firmwareName.isEmpty { return }
    if env["HPJBIG_ASSUME_FIRMWARE"] != nil { return }   // for tests

    var buf = [CChar](repeating: 0, count: 2048)
    var len = Int32(buf.count - 1)
    let st = cupsSideChannelDoRequest(CUPS_SC_CMD_GET_DEVICE_ID, &buf, &len, 5.0)
    if st != CUPS_SC_STATUS_OK || len <= 0 {
        msg("DEBUG", "Device ID not available (status \(st.rawValue)); not sending firmware")
        return
    }
    let devid = String(decoding: buf[0..<Int(len)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    msg("DEBUG", "Printer device ID: \(devid)")
    if devid.contains("FWVER") {
        msg("DEBUG", "Printer firmware already loaded")
        return
    }
    // The name comes from the PPD; refuse anything that is not a plain
    // file name so it cannot point outside the firmware folder.
    let name = settings.firmwareName
    if name.contains("/") || name.hasPrefix(".") {
        msg("ERROR", "Bad firmware name \(name) in the PPD")
        return
    }
    let path = firmwareDir + "/" + name
    guard let data = FileManager.default.contents(atPath: path) else {
        msg("ERROR", "The printer needs its firmware, but \(path) is missing. "
            + "Run 'sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware'.")
        return
    }
    msg("INFO", "Sending printer firmware \(name)")
    FileHandle.standardError.write(Data("STATE: +hpjbig-firmware-loading\n".utf8))
    write([UInt8](data))
    sleep(10)   // give the printer time to boot the new firmware
    FileHandle.standardError.write(Data("STATE: -hpjbig-firmware-loading\n".utf8))
}

// MARK: raster

var fd: Int32 = 0
if args.count == 7 {
    fd = open(args[6], O_RDONLY)
    if fd < 0 { die("Unable to open raster file \(args[6]): \(String(cString: strerror(errno)))") }
}
guard let ras = cupsRasterOpen(fd, CUPS_RASTER_READ) else { die("Unable to read raster data") }

func tupleString<T>(_ t: T) -> String? {
    withUnsafeBytes(of: t) { buf in
        let s = String(decoding: buf.prefix(while: { $0 != 0 }), as: UTF8.self)
        return s.isEmpty ? nil : s
    }
}

func dateTime() -> String {
    if let fixed = env["HPJBIG_FIXED_DATETIME"] {
        return String(decoding: Array(fixed.utf8).prefix(14), as: UTF8.self)
    }
    var now = time(nil)
    var tmv = tm()
    localtime_r(&now, &tmv)
    var buf = [CChar](repeating: 0, count: 16)
    strftime(&buf, buf.count, "%Y%m%d%H%M%S", &tmv)
    return String(cString: buf)
}

var writer = StreamWriter(settings: settings)
var status: BackChannelStatus? = nil
var header = cups_page_header2_t()
var page = 0
while !canceled() && cupsRasterReadHeader2(ras, &header) != 0 {
    page += 1
    if page == 1 {
        maybeSendFirmware()
        status = BackChannelStatus.start(style: statusStyle)
        writer.startDocument(dateTime: dateTime())
        write(writer.take())
    }
    FileHandle.standardError.write(Data("PAGE: \(page) 1\n".utf8))

    let info = RasterPageInfo(
        width: Int(header.cupsWidth), height: Int(header.cupsHeight),
        xres: Int(header.HWResolution.0), yres: Int(header.HWResolution.1),
        bytesPerLine: Int(header.cupsBytesPerLine),
        bitsPerPixel: Int(header.cupsBitsPerPixel), bitsPerColor: Int(header.cupsBitsPerColor),
        colorSpace: Int(header.cupsColorSpace.rawValue),
        pageWidthPt: Double(header.PageSize.0), pageHeightPt: Double(header.PageSize.1),
        imagingBox: (Double(header.ImagingBoundingBox.0), Double(header.ImagingBoundingBox.1),
                     Double(header.ImagingBoundingBox.2), Double(header.ImagingBoundingBox.3)),
        margins: (Double(header.Margins.0), Double(header.Margins.1)),
        pageSizeName: tupleString(header.cupsPageSizeName))

    let bpl = info.bytesPerLine
    var rowBuf = [UInt8](repeating: 0, count: max(bpl, 1))
    let readRow: () -> [UInt8]? = {
        let n = rowBuf.withUnsafeMutableBufferPointer { cupsRasterReadPixels(ras, $0.baseAddress, UInt32(bpl)) }
        return n == UInt32(bpl) ? rowBuf : nil
    }

    do {
        guard let r = try renderPage(info, settings: settings, pageNumber: page,
                                     readRow: readRow, canceled: canceled) else { break }
        if !r.paperExact {
            msg("WARNING", String(format: "Page size %.0fx%.0f pt is not a standard size; using %@ settings",
                                  info.pageWidthPt, info.pageHeightPt, r.paper.name))
        }
        if verbose {
            msg("DEBUG", "Page \(page): raster \(info.width)x\(info.height) @ \(info.xres)x\(info.yres) dpi, "
                + "\(info.bitsPerPixel) bpp, cs \(info.colorSpace); paper \(r.paper.name) (code \(r.paper.code)); "
                + "raster at \(r.rasterOrigin.0),\(r.rasterOrigin.1); image \(r.geometry.width)x\(r.geometry.height) "
                + "(jbig width \(r.geometry.jbigWidth))")
        }
        var bitmap = r.bitmap
        let (bih, data) = JBIG.encode(bitmap: &bitmap, width: r.geometry.jbigWidth,
                                      height: r.geometry.height, linesPerStripe: 128)
        writer.page(r.geometry, bih: bih, data: data)
        write(writer.take())
    } catch {
        die("\(error)")
    }
}

if page > 0 {
    writer.endDocument()
    write(writer.take())
    status?.waitForJobEnd(canceled: canceled)
} else {
    msg("WARNING", "No pages found in the raster data")
}
cupsRasterClose(ras)
if fd != 0 { close(fd) }
if let ppd = ppd { PPD_close(ppd) }
cupsFreeOptions(numOptions, options)
if canceled() { exit(1) }
msg("INFO", "Ready to print.")
