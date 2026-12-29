// swift-tools-version: 6.0

import Foundation
import PackageDescription

let package = Package(
    name: "DoorayBoard",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "DoorayBoard", targets: ["DoorayBoard"]),
        .executable(name: "DoorayBoardScreenshots", targets: ["DoorayBoardScreenshots"]),
        .library(name: "DoorayBoardCore", targets: ["DoorayBoardCore"]),
        .library(name: "DoorayBoardAdapters", targets: ["DoorayBoardAdapters"]),
        .library(name: "DoorayBoardUI", targets: ["DoorayBoardUI"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "DoorayBoardCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "DoorayBoardAdapters",
            dependencies: ["DoorayBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "DoorayBoardUI",
            dependencies: ["DoorayBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "DoorayBoard",
            dependencies: [
                "DoorayBoardCore",
                "DoorayBoardAdapters",
                "DoorayBoardUI",
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "DoorayBoardScreenshots",
            dependencies: [
                "DoorayBoardCore",
                "DoorayBoardUI",
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "DoorayBoardCoreTests",
            dependencies: ["DoorayBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "DoorayBoardAdaptersTests",
            // CLI and lifecycle fixtures need the adjacent app executable too.
            dependencies: ["DoorayBoardAdapters", "DoorayBoardCore", "DoorayBoardScreenshots", "DoorayBoard"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "DoorayBoardUITests",
            dependencies: ["DoorayBoardUI", "DoorayBoardCore", "DoorayBoardAdapters", "DoorayBoard"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)

// test.sh alone opts into this reduced graph. A test filter would still build
// all targets with SwiftPM 6.0/6.1.
if let shard = ProcessInfo.processInfo.environment["DOORAY_BOARD_TEST_SHARD"] {
    let targets = Dictionary(uniqueKeysWithValues: package.targets.map { ($0.name, $0) })
    guard targets[shard]?.type == .test else {
        fatalError("Unknown DoorayBoard test target: \(shard)")
    }

    var required: Set<String> = []
    var pending = [shard]
    while let name = pending.popLast() {
        guard required.insert(name).inserted else { continue }
        for dependency in targets[name]!.dependencies {
            switch dependency {
            case let .targetItem(name, _), let .byNameItem(name, _):
                pending.append(name)
            default:
                fatalError("Expected a local target dependency in \(name)")
            }
        }
    }

    package.targets.removeAll { !required.contains($0.name) }
    // Each product exposes the single target of the same name.
    package.products.removeAll { !required.contains($0.name) }
}
