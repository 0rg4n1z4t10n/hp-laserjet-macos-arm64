// SPDX-License-Identifier: Apache-2.0

// How pages go to foo2zjs and foo2xqx, which turn them into the printers'
// languages: the margins their wrappers use, their command lines, and the
// PBM pages they read.

/// Unprintable margins in 1200x600 dots: upper left and lower right.
public struct Margins: Equatable {
    public var ulx: Int, uly: Int, lrx: Int, lry: Int
    public init(ulx: Int, uly: Int, lrx: Int, lry: Int) {
        self.ulx = ulx; self.uly = uly; self.lrx = lrx; self.lry = lry
    }
}

/// The margins foo2zjs's wrappers use, as third_party/foo2zjs-margins.sh
/// writes them: "zjs|xqx CODE ULX ULY LRX LRY" per line.
public struct MarginTable {
    var table: [String: Margins] = [:]

    public init(text: String) {
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ").map(String.init)
            guard f.count == 6, let code = Int(f[1]), let a = Int(f[2]), let b = Int(f[3]),
                  let c = Int(f[4]), let d = Int(f[5]) else { continue }
            table["\(f[0]) \(code)"] = Margins(ulx: a, uly: b, lrx: c, lry: d)
        }
    }

    public var isEmpty: Bool { table.isEmpty }

    public func margins(_ language: PrinterLanguage, paperCode: Int) -> Margins? {
        table["\(language.isZjStream ? "zjs" : "xqx") \(paperCode)"]
    }
}

/// The program and options for one run of pages of the same size.
public func foo2zjsCommand(_ s: JobSettings, paperCode: Int, width: Int, height: Int,
                           margins m: Margins) -> (program: String, arguments: [String]) {
    var a = ["-r\(outputXRes)x\(outputYRes)", "-g\(width)x\(height)", "-p\(paperCode)",
             "-m\(s.mediaType)", "-n1", "-d1", "-s\(s.source)"]
    switch s.language {
    case .zjs: a += ["-z2", "-P", "-L0"]
    case .zjs1: a += ["-z1", "-P", "-L0"]
    case .xqx: break
    }
    a += ["-u\(m.ulx)x\(m.uly)", "-l\(m.lrx)x\(m.lry)", "-T\(s.density)"]
    if s.economode { a.append("-t") }
    return (s.language.isZjStream ? "foo2zjs" : "foo2xqx", a)
}

/// The header of a raw PBM (P4) page.
public func pbmHeader(width: Int, height: Int) -> [UInt8] {
    Array("P4\n\(width) \(height)\n".utf8)
}
