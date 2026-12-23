// swift-tools-version: 5.10
// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

/// The options 7-Zip's own makefiles use for a 7z-only build. Without optimization, turning a
/// password into a key is painfully slow, so debug builds get it too.
let sevenZip: [CSetting] = [
    .define("NDEBUG"), .define("_REENTRANT"),
    .define("Z7_DEFLATE_EXTRACT_ONLY"), .define("Z7_BZIP2_EXTRACT_ONLY"),
    .unsafeFlags(["-w", "-O2"]),
]
let sevenZipCxx: [CXXSetting] = [
    .define("NDEBUG"), .define("_REENTRANT"),
    .define("Z7_DEFLATE_EXTRACT_ONLY"), .define("Z7_BZIP2_EXTRACT_ONLY"),
    .unsafeFlags(["-w", "-O2"]),
]

let package = Package(
    name: "MacRAR",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacRAR", targets: ["MacRAR"]),
        .executable(name: "FinderMenu", targets: ["FinderMenu"]),
        .library(name: "ArchiveKit", targets: ["ArchiveKit"]),
    ],
    targets: [
        // Declarations for the libarchive that ships with macOS. The SDK has the
        // library but not its header.
        .target(name: "CArchive", linkerSettings: [.linkedLibrary("archive")]),
        // The 7z engine from the original 7-Zip source, with a small C interface on top.
        .target(name: "SevenZip", exclude: ["README.md", "7zip/DOC"], cSettings: sevenZip, cxxSettings: sevenZipCxx),
        // What the app, the engine and the Finder extension all need.
        .target(name: "Common"),
        .target(name: "ArchiveKit", dependencies: ["CArchive", "SevenZip", "Common"]),
        .executableTarget(name: "MacRAR", dependencies: ["ArchiveKit", "Common"]),
        // The Finder menu. build-app.sh wraps it in an app extension.
        .executableTarget(name: "FinderMenu", dependencies: ["Common"], linkerSettings: [.linkedFramework("FinderSync")]),
        .testTarget(name: "ArchiveKitTests", dependencies: ["ArchiveKit", "CArchive", "SevenZip", "Common"]),
    ],
    cxxLanguageStandard: .cxx17
)
