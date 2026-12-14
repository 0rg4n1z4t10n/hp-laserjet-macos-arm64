// CUPS printer queues that use an hpjbig driver: parsing lpoptions output
// and finding the queue a launch names.  Used by the Printer Utility.
//
// Copyright (C) 2026 hpjbig contributors.  GNU GPL, version 2 or later.

import Foundation

public struct PrinterQueue: Identifiable, Hashable {
    public var id: String { name }
    public var name: String      // the CUPS queue name
    public var info: String      // the name Printers & Scanners shows
    public var model: String     // printer-make-and-model, "..., hpjbig 0.2.40"
    public var uri: String       // device-uri

    public var label: String { info.isEmpty ? name : info }

    /// Models with Wi-Fi settings this app can change (as scripts/gen-ppds.py).
    public var hasWifi: Bool {
        if model.contains("M1217nfw") || model.contains("M1218nf") { return true }
        return model.range(of: #"P1[0-9]{3}w\b"#, options: .regularExpression) != nil
    }
}


extension PrinterQueue {
    public init(name: String, info: String, model: String, uri: String) {
        self.name = name; self.info = info; self.model = model; self.uri = uri
    }
}

public enum QueueParsing {
    /// lpoptions prints name=value pairs separated by spaces; a value with
    /// spaces is quoted ('...' or "...") or has them escaped with "\".
    public static func parseOptions(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", val = "", inKey = true, quote: Character? = nil, escape = false
        func flush() {
            if !key.isEmpty { out[key] = val }
            key = ""; val = ""; inKey = true
        }
        for ch in s {
            if escape { if inKey { key.append(ch) } else { val.append(ch) }; escape = false; continue }
            if ch == "\\" { escape = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else if inKey { key.append(ch) } else { val.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; continue }
            if ch.isWhitespace { flush(); continue }
            if inKey && ch == "=" { inKey = false; continue }
            if inKey { key.append(ch) } else { val.append(ch) }
        }
        flush()
        return out
    }

    /// The queue named by something the app was opened with: a queue name,
    /// a printer's shown name, an ipp://.../printers/NAME URL or a path
    /// ending in NAME or NAME.ppd.
    public static func named(_ hints: [String], in queues: [PrinterQueue]) -> PrinterQueue? {
        for h in hints {
            var cands = [h]
            if let u = URL(string: h), !u.lastPathComponent.isEmpty { cands.append(u.lastPathComponent) }
            let last = (h as NSString).lastPathComponent
            cands += [last, (last as NSString).deletingPathExtension]
            for c in cands where !c.isEmpty {
                if let q = queues.first(where: { $0.name == c || $0.info == c }) { return q }
            }
        }
        return nil
    }
}

