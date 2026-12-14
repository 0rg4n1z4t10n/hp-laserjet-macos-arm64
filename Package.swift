// swift-tools-version:5.9
// The Swift version of the driver and its tools.  The C sources in src/
// stay as the reference that CI compares these programs against.
import PackageDescription

let package = Package(
    name: "hpjbig",
    platforms: [.macOS(.v11)],
    products: [
        .executable(name: "rastertohpjbig", targets: ["rastertohpjbig"]),
        .executable(name: "arm2hpdl", targets: ["arm2hpdl"]),
        .executable(name: "hpjbig-wifi", targets: ["hpjbig-wifi"]),
        .executable(name: "hpjbig-firmwared", targets: ["hpjbig-firmwared"]),
    ],
    targets: [
        // libcups (raster, PPD, side channel): the filter's only C calls.
        .systemLibrary(name: "CCups", path: "Sources/CCups"),
        // Everything that does not talk to the system, in plain Swift.
        .target(name: "HPJBIGCore", path: "Sources/HPJBIGCore"),
        .executableTarget(name: "rastertohpjbig", dependencies: ["CCups", "HPJBIGCore"],
                          path: "Sources/rastertohpjbig"),
        .executableTarget(name: "arm2hpdl", dependencies: ["HPJBIGCore"], path: "Sources/arm2hpdl"),
        .executableTarget(name: "hpjbig-wifi", dependencies: ["HPJBIGCore"], path: "Sources/hpjbig-wifi",
                          linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .executableTarget(name: "hpjbig-firmwared", dependencies: ["HPJBIGCore"],
                          path: "Sources/hpjbig-firmwared"),
        .testTarget(name: "HPJBIGCoreTests", dependencies: ["HPJBIGCore"], path: "Tests/HPJBIGCoreTests"),
    ],
    swiftLanguageVersions: [.v5]
)
