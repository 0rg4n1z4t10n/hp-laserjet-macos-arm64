// HP's firmware download format, as made by foo2zjs's arm2hpdl.c
// (Copyright (C) Rick Richardson, GNU GPL version 2 or later), and the
// choice of firmware file for each printer.

public enum FirmwareError: Error, CustomStringConvertible {
    case tooShort
    case oddLength
    case unknownFormat

    public var description: String {
        switch self {
        case .tooShort: return "Premature EOF"
        case .oddLength: return "We should never see an odd number of bytes in this app."
        case .unknownFormat: return "I don't understand this file at all!"
        }
    }
}

public enum HPDownload {
    /// Adds HP's download header and trailer to an ARM ELF firmware image.
    /// A file that already has the header is returned unchanged, and a
    /// file that starts with "20" (HP's .acl form) is wrapped in PJL.
    public static func wrap(_ file: [UInt8]) throws -> [UInt8] {
        guard file.count >= 4 else { throw FirmwareError.tooShort }
        var out: [UInt8] = []
        out.reserveCapacity(file.count + 64)

        if file[0..<4].elementsEqual([0x7f, 0x45, 0x4c, 0x46]) {           // "\177ELF"
            if file.count & 1 != 0 { throw FirmwareError.oddLength }
            let size = UInt32(truncatingIfNeeded: file.count + 12 + 4)
            out += [0xbe, 0xef] + Array("ABCDEFGH".utf8)
            out += [UInt8(truncatingIfNeeded: size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                    UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)]
            out += [0, 0, 0]
            let sechdr: [UInt8] = [0xc0, 0xde] + Array("ABCDEFGH".utf8) + [0, 0]
            out += sechdr
            var check = checksum(sechdr) + checksum(file)
            out += file
            while check >> 16 != 0 {
                check = (check & 0xffff) + (check >> 16)
            }
            check = ~check
            out += [0xff, 0xff, UInt8(truncatingIfNeeded: check), UInt8(truncatingIfNeeded: check >> 8)]
        } else if file[0..<4].elementsEqual([0xbe, 0xef, 0x41, 0x42]) {     // "\276\357AB"
            out += file
        } else if file[0] == 0x32 && file[1] == 0x30 {                        // "20"
            let size = UInt32(truncatingIfNeeded: file.count - 8)
            out += Array("\u{1b}%-12345X@PJL ENTER LANGUAGE=ACL\r\n".utf8)
            out += [0x00, 0xac, 0xc0, 0xde,
                    UInt8(truncatingIfNeeded: size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                    UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)]
            out += file
            out += Array("\u{1b}%-12345X".utf8)
        } else {
            throw FirmwareError.unknownFormat
        }
        return out
    }

    /// Sum of little-endian 16-bit words (the length must be even).
    static func checksum(_ b: [UInt8]) -> Int64 {
        var c: Int64 = 0
        var i = 0
        while i + 1 < b.count {
            c += Int64(b[i]) | (Int64(b[i + 1]) << 8)
            i += 2
        }
        return c
    }
}

// MARK: which printers need firmware

public enum FirmwareModels {
    /// Substring of the IEEE 1284 MDL field, and the firmware file it gets.
    /// Order matters: "P1505n" must be tried before "P1505".
    public static let table: [(model: String, firmware: String?)] = [
        ("P1005", "sihpP1005.dl"),
        ("P1006", "sihpP1006.dl"),
        ("P1007", "sihpP1005.dl"),
        ("P1008", "sihpP1006.dl"),
        ("P1009", "sihpP1006.dl"),   // as HP's own driver did
        ("P1505n", nil),             // no firmware download (HP, HPLIP)
        ("P1505", "sihpP1505.dl"),
    ]

    /// The firmware file for a device ID, or nil when the printer needs none.
    public static func firmware(forDeviceID devid: String) -> String? {
        guard let r = devid.range(of: "MDL:") else { return nil }
        let rest = devid[r.lowerBound...]
        let mdl = rest.prefix(while: { $0 != ";" })
        for m in table where mdl.contains(m.model) {
            return m.firmware
        }
        return nil
    }
}

/// One printer from the CUPS usb backend's device list, whose lines look like
///   direct usb://HP/LaserJet%20P1005?serial=XXX "HP LaserJet P1005" "..." "MFG:...;MDL:...;" ""
public struct BackendDevice {
    public let uri: String
    public let deviceID: String

    /// Parses one line; nil for lines that are not usb printers.
    public init?(line: String) {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 2, fields[1].hasPrefix("usb://") else { return nil }
        uri = String(fields[1].prefix(1023))
        // The device ID is the 4th quoted field (after the 5th quote mark).
        let chars = Array(line)
        var quotes = 0
        var i = 0
        while i < chars.count && quotes < 5 {
            if chars[i] == "\"" { quotes += 1 }
            i += 1
        }
        guard quotes == 5 else { return nil }
        var j = i
        while j < chars.count && chars[j] != "\"" && chars[j] != "\n" { j += 1 }
        deviceID = String(chars[i..<j])
    }
}
