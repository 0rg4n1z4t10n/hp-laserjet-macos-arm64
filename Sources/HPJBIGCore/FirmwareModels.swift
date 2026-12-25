// SPDX-License-Identifier: Apache-2.0

// Which printers need firmware sent to them, and the CUPS usb backend's
// device list.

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
