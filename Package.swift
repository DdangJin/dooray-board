// swift-tools-version: 6.0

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
            dependencies: ["DoorayBoardAdapters", "DoorayBoardCore", "DoorayBoardScreenshots"],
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
