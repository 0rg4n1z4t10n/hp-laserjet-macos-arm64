// SPDX-License-Identifier: GPL-2.0-or-later
// HP's firmware download format, as made by foo2zjs's arm2hpdl.c
// (Copyright (C) Rick Richardson, GNU GPL version 2 or later).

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
