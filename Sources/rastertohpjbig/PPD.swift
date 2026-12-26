// SPDX-License-Identifier: Apache-2.0
// The PPD calls the filter needs.  Apple's SDK marks libcups's PPD API as
// deprecated, which Swift treats as unavailable, but CUPS filters still
// read PPDs this way and libcups still exports these functions.  They are
// looked up by name once, with the C signatures from <cups/ppd.h>.
import CCups
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func cupsSymbol<T>(_ name: String, _ type: T.Type) -> T {
    #if canImport(Darwin)
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    #else
    let rtldDefault: UnsafeMutableRawPointer? = nil
    #endif
    guard let p = dlsym(rtldDefault, name) else {
        fatalError("libcups has no \(name)")
    }
    return unsafeBitCast(p, to: type)
}

typealias PPDFile = UnsafeMutablePointer<ppd_file_t>

private let _ppdOpenFile = cupsSymbol("ppdOpenFile",
    (@convention(c) (UnsafePointer<CChar>?) -> PPDFile?).self)
private let _ppdClose = cupsSymbol("ppdClose",
    (@convention(c) (PPDFile?) -> Void).self)
private let _ppdMarkDefaults = cupsSymbol("ppdMarkDefaults",
    (@convention(c) (PPDFile?) -> Void).self)
private let _cupsMarkOptions = cupsSymbol("cupsMarkOptions",
    (@convention(c) (PPDFile?, Int32, UnsafeMutablePointer<cups_option_t>?) -> Int32).self)
private let _ppdFindAttr = cupsSymbol("ppdFindAttr",
    (@convention(c) (PPDFile?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<ppd_attr_t>?).self)
private let _ppdFindMarkedChoice = cupsSymbol("ppdFindMarkedChoice",
    (@convention(c) (PPDFile?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<ppd_choice_t>?).self)

func PPD_openFile(_ path: String) -> PPDFile? { _ppdOpenFile(path) }
func PPD_close(_ ppd: PPDFile) { _ppdClose(ppd) }
func PPD_markDefaults(_ ppd: PPDFile) { _ppdMarkDefaults(ppd) }
func PPD_markOptions(_ ppd: PPDFile, _ n: Int32, _ opts: UnsafeMutablePointer<cups_option_t>?) -> Int32 {
    _cupsMarkOptions(ppd, n, opts)
}
func PPD_findAttr(_ ppd: PPDFile, _ name: String, _ spec: String?) -> UnsafeMutablePointer<ppd_attr_t>? {
    if let spec = spec { return _ppdFindAttr(ppd, name, spec) }
    return _ppdFindAttr(ppd, name, nil)
}
func PPD_findMarkedChoice(_ ppd: PPDFile, _ option: String) -> UnsafeMutablePointer<ppd_choice_t>? {
    _ppdFindMarkedChoice(ppd, option)
}
