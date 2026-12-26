// swift-tools-version:5.9
// SPDX-License-Identifier: Apache-2.0
// The Swift version of the driver and its tools.  The C sources in src/
// stay as the reference that CI compares these programs against.
import PackageDescription

let package = Package(
    name: "hpjbig",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "rastertohpjbig", targets: ["rastertohpjbig"]),
        .executable(name: "arm2hpdl", targets: ["arm2hpdl"]),
        .executable(name: "hpjbig-wifi", targets: ["hpjbig-wifi"]),
        .executable(name: "hpjbig-firmwared", targets: ["hpjbig-firmwared"]),
        .executable(name: "hpjbig-utility", targets: ["hpjbig-utility"]),
        .executable(name: "commandtohpjbig", targets: ["commandtohpjbig"]),
    ],
    targets: [
        // libcups (raster, PPD, side channel): the filter's only C calls.
        .systemLibrary(name: "CCups", path: "Sources/CCups"),
        // Everything that does not talk to the system, in plain Swift.
        .target(name: "HPJBIGCore", path: "Sources/HPJBIGCore"),
        // The code derived from GPL programs (foo2zjs, JBIG-KIT, HPLIP),
        // kept apart so that only the programs that need it are GPL.
        .target(name: "HPJBIGGPL", dependencies: ["HPJBIGCore"], path: "Sources/HPJBIGGPL"),
        .executableTarget(name: "rastertohpjbig", dependencies: ["CCups", "HPJBIGCore", "HPJBIGGPL"],
                          path: "Sources/rastertohpjbig"),
        .executableTarget(name: "arm2hpdl", dependencies: ["HPJBIGCore", "HPJBIGGPL"], path: "Sources/arm2hpdl"),
        // The two ways to reach a printer's settings (network and USB),
        // shared by the hpjbig-wifi command and the Printer Utility app.
        .target(name: "HPJBIGWifi", dependencies: ["HPJBIGCore"], path: "Sources/HPJBIGWifi",
                linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .executableTarget(name: "hpjbig-wifi", dependencies: ["HPJBIGCore", "HPJBIGGPL", "HPJBIGWifi"],
                          path: "Sources/hpjbig-wifi"),
        // "hpjbig Printer Utility": Wi-Fi setup in a window.  build-pkg.sh
        // wraps it in an .app bundle; Printers & Scanners opens it through
        // the PPDs' *APPrinterUtilityPath.
        .executableTarget(name: "hpjbig-utility", dependencies: ["HPJBIGCore", "HPJBIGGPL", "HPJBIGWifi"],
                          path: "Sources/hpjbig-utility",
                          linkerSettings: [.linkedFramework("SwiftUI"), .linkedFramework("AppKit")]),
        // The CUPS command filter: supply levels for Printers & Scanners.
        .executableTarget(name: "commandtohpjbig", dependencies: ["HPJBIGCore", "HPJBIGWifi"],
                          path: "Sources/commandtohpjbig"),
        .executableTarget(name: "hpjbig-firmwared", dependencies: ["HPJBIGCore"],
                          path: "Sources/hpjbig-firmwared"),
        .testTarget(name: "HPJBIGCoreTests", dependencies: ["HPJBIGCore", "HPJBIGGPL"], path: "Tests/HPJBIGCoreTests"),
    ],
    swiftLanguageVersions: [.v5]
)
