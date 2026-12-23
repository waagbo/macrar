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

/// The options UnRAR's own makefile uses to build it as a library. It has one global object for
/// errors, which `ErrHandler` turns into one for each thread (see bridge.cpp).
let unrar: [CXXSetting] = [
    .define("RARDLL"), .define("RAR_SMP"), .define("_FILE_OFFSET_BITS", to: "64"), .define("_LARGEFILE_SOURCE"),
    .define("NDEBUG"), .define("ErrHandler", to: "(*unrarErrors())"),
    .unsafeFlags(["-w", "-O2"]),
]
/// The files its makefile compiles for that. They include the others.
let unrarSources = [
    "archive", "arcread", "blake2s", "cmddata", "consio", "crc", "crypt", "dll", "encname", "errhnd", "extinfo", "extract",
    "filcreat", "file", "filefn", "filestr", "find", "getbits", "global", "hash", "headers", "largepage", "list", "match",
    "options", "pathfn", "qopen", "rar", "rarvm", "rawread", "rdwrfn", "resource", "rijndael", "rs16", "scantree",
    "secpassword", "sha1", "sha256", "smallfn", "strfn", "strlist", "system", "threadpool", "timefn", "ui", "unicode",
    "unpack", "volume",
].map { "unrar/\($0).cpp" }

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
        // RARLAB's UnRAR source, which only opens archives, with a small C interface on top.
        .target(name: "UnRAR", sources: ["bridge.cpp"] + unrarSources, cxxSettings: unrar),
        // The LZMA encoder from 7-Zip 4.65, which Torrent7z needs. packer.c includes the original files.
        .target(name: "Torrent7z", exclude: ["README.md", "lzma465"], sources: ["packer.c"],
                cSettings: [.define("COMPRESS_MF_MT"), .headerSearchPath("threads"), .unsafeFlags(["-w", "-O2"])],
                linkerSettings: [.linkedLibrary("z")]),
        // What the app, the engine and the Finder extension all need.
        .target(name: "Common"),
        .target(name: "ArchiveKit", dependencies: ["CArchive", "SevenZip", "Torrent7z", "UnRAR", "Common"]),
        .executableTarget(name: "MacRAR", dependencies: ["ArchiveKit", "Common"]),
        // The Finder menu. build-app.sh wraps it in an app extension.
        .executableTarget(name: "FinderMenu", dependencies: ["Common"], linkerSettings: [.linkedFramework("FinderSync")]),
        .testTarget(name: "ArchiveKitTests", dependencies: ["ArchiveKit", "CArchive", "SevenZip", "Common"]),
    ],
    cxxLanguageStandard: .cxx17
)
