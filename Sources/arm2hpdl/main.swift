// SPDX-License-Identifier: GPL-2.0-or-later
// arm2hpdl - add HP's download header and trailer to an ARM ELF firmware
// image.  Swift version of foo2zjs's arm2hpdl.c by Rick Richardson
// (GNU GPL version 2 or later); same options and output.

import Foundation
import HPJBIGCore
import HPJBIGGPL

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    Usage:
    \tarm2hpdl [options] sihp1005.img > sihp1005.dl

    \tAdd HP download header/trailer to an ARM ELF binary.
    \tIf the file already has an HP header, just copy it to stdout.

    Options:
           -D lvl      Set Debug level [0]

    """.utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
var debug = 0
while let a = args.first, a.hasPrefix("-"), a != "-" {
    args.removeFirst()
    if a == "-D", let v = args.first, let n = Int(v) {
        debug = n
        args.removeFirst()
    } else if a.hasPrefix("-D"), let n = Int(a.dropFirst(2)) {
        debug = n
    } else {
        usage()
    }
}
if args.count != 1 { usage() }

guard let data = FileManager.default.contents(atPath: args[0]) else {
    FileHandle.standardError.write(Data("Error: Can't open '\(args[0])'\n".utf8))
    exit(1)
}
do {
    let file = [UInt8](data)
    if debug > 0 && file.starts(with: [0xbe, 0xef, 0x41, 0x42]) {
        FileHandle.standardError.write(Data("Warning: This file already has an HP header.  I will just copy it to stdout.\n".utf8))
    }
    let out = try HPDownload.wrap(file)
    FileHandle.standardOutput.write(Data(out))
} catch {
    FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
    exit(1)
}
