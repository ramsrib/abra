// swift-tools-version:5.9
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let tinyAsrLibPath = packageDir + "/Vendor/libtinyasr.a"
let hasTinyASR = FileManager.default.fileExists(atPath: tinyAsrLibPath)

var targets: [Target] = []
var shellDeps: [Target.Dependency] = []
var shellSwiftSettings: [SwiftSetting] = []
var shellLinkerSettings: [LinkerSetting] = [
    // Embed Info.plist (mic usage description, bundle id) into the
    // bare executable via a linker section. Required for the mic
    // permission prompt when launched outside a terminal.
    .unsafeFlags([
        "-Xlinker", "-sectcreate",
        "-Xlinker", "__TEXT",
        "-Xlinker", "__info_plist",
        "-Xlinker", "Sources/AbraShell/Info.plist",
    ])
]

if hasTinyASR {
    targets.append(
        .target(
            name: "CTinyASR",
            path: "Sources/CTinyASR",
            publicHeadersPath: "include"
        )
    )
    shellDeps.append("CTinyASR")
    shellSwiftSettings.append(.define("ABRA_HAS_TINYASR"))
    shellLinkerSettings.append(.unsafeFlags([tinyAsrLibPath]))
}

targets.append(
    .executableTarget(
        name: "AbraShell",
        dependencies: shellDeps,
        path: "Sources/AbraShell",
        exclude: ["Info.plist"],
        swiftSettings: shellSwiftSettings,
        linkerSettings: shellLinkerSettings
    )
)

let package = Package(
    name: "AbraShell",
    platforms: [.macOS(.v14)],
    targets: targets
)
