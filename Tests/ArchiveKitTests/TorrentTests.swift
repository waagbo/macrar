// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation
import Testing
@testable import ArchiveKit

/// Set TORRENTZIP to a copy of https://github.com/0-wiz-0/trrntzip and TORRENT7Z to one of
/// https://github.com/BubblesInTheTub/torrent7z to compare with the archives that come with them.
private func reference(_ name: String) -> URL? {
    ProcessInfo.processInfo.environment[name].map { URL(fileURLWithPath: $0) }
}

@Suite struct TorrentReferences {
    private static let trrntzip = reference("TORRENTZIP")?.appendingPathComponent("regress")
    private static let t7z = reference("TORRENT7Z")?.appendingPathComponent("windows_src/src/torrent7z")

    /// Items for the entries of a ZIP, with exactly the names it has.
    private static func items(of zip: URL, in scratch: Scratch) throws -> [DiskItem] {
        let reader = try LibArchiveReader(url: zip, password: nil)
        var items: [DiskItem] = []
        while let entry = try reader.next() {
            let name = reader.path(of: entry), url = scratch.url.appendingPathComponent("item \(items.count)")
            var data = Data()
            try reader.readData { data.append(contentsOf: $0) }
            try data.write(to: url)
            let isFolder = name.hasSuffix("/")
            items.append(DiskItem(url: url, path: isFolder ? String(name.dropLast()) : name, mode: isFolder ? S_IFDIR : S_IFREG,
                                  size: Int64(data.count), modified: 0))
        }
        return items
    }

    @Test(.enabled(if: trrntzip != nil), arguments: [
        "dircase", "directories", "directories-2", "empty", "longname", "modified", "small",
        "sort-unsorted sort-sorted", "sort-unsorted-dupes sort-sorted-dupes",
    ])
    func trrntzipMakesTheSame(name: String) throws {
        let scratch = try Scratch(), names = name.split(separator: " ")
        let folder = try #require(Self.trrntzip), output = scratch.url.appendingPathComponent("out.zip")
        let expected = folder.appendingPathComponent("\(names.last!).tzip")
        try TorrentZip.create(Self.items(of: folder.appendingPathComponent("\(names[0]).zip"), in: scratch), at: output) { _ in }
        #expect(try Data(contentsOf: output) == Data(contentsOf: expected))
        #expect(TorrentZip.mark(of: expected) == .intact)
    }

    /// Apart from the others because libarchive takes this entry for a folder.
    @Test(.enabled(if: trrntzip != nil))
    func trrntzipKeepsBackslashes() throws {
        let scratch = try Scratch(), output = scratch.url.appendingPathComponent("out.zip")
        let file = try scratch.file("file", "\\\n")
        try TorrentZip.create([DiskItem(url: file, path: "\\", mode: S_IFREG, size: 2, modified: 0)], at: output) { _ in }
        #expect(try Data(contentsOf: output) == Data(contentsOf: #require(Self.trrntzip).appendingPathComponent("backslash.tzip")))
    }

    @Test(.enabled(if: t7z != nil))
    func torrent7zMakesTheSame() throws {
        let scratch = try Scratch(), folder = try #require(Self.t7z)
        // The files that went into makefile.7z and sample.7z.
        let text = try Data(contentsOf: folder.appendingPathComponent("makefile_debug"))
        let windows = Data(text.split(separator: 10, omittingEmptySubsequences: false).joined(separator: [13, 10]))
        let makefile = scratch.url.appendingPathComponent("makefile")
        try windows.write(to: makefile)
        for (source, name) in [(makefile, "makefile.7z"), (folder.appendingPathComponent("test"), "sample.7z")] {
            let output = scratch.url.appendingPathComponent(name), expected = folder.appendingPathComponent(name)
            try Torrent7zBackend.create(DiskItem.scan([source], under: ""), at: output, stop: StopFlag()) { _ in }
            var (made, original) = (try Data(contentsOf: output), try Data(contentsOf: expected))
            if name == "makefile.7z" {
                // This one was made with the option to leave out the name, which MacRAR doesn't have.
                let property = Data([0x11, 19, 0]) + "makefile\0".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
                made.removeSubrange(try #require(made.range(of: property)))
                // The start and the signature hold checksums that cover the name.
                (made, original) = (made[32..<made.count - 38], original[32..<original.count - 38])
            }
            #expect(made == original, "\(name)")
            #expect(Torrent7zBackend.mark(of: expected) == .intact && Torrent7zBackend.mark(of: output) == .intact)
        }
    }
}

/// Data that is the same every time: text, repeats, noise and x86-like calls and jumps.
private func made(_ size: Int, seed: UInt64) -> Data {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    func next(_ limit: Int) -> Int {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Int(state >> 33) % limit
    }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(size + 700)
    while bytes.count < size {
        switch next(5) {
        case 0: for _ in 0..<next(200) { bytes.append(UInt8(next(256))) }
        case 1 where bytes.count > 10:
            let start = bytes.count - 1 - next(min(bytes.count - 1, 300_000))
            for index in 0..<next(400) { bytes.append(bytes[start + index]) }
        case 2: bytes += [UInt8](repeating: UInt8(next(256)), count: next(300))
        case 3:
            let target = Int32(next(size)) - Int32(bytes.count) - 5
            bytes += [[0xE8], [0xE9], [0x0F, 0x84]][next(3)] + withUnsafeBytes(of: target.littleEndian) { [UInt8]($0) }
        default: bytes += Array("The quick brown fox jumps over the lazy dog. ".utf8.prefix(next(45)))
        }
    }
    return Data(bytes.prefix(size))
}

private func digest(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

@Suite struct TorrentFormats {
    /// Many kinds of files, in and out of folders, with names that sort differently by case and type.
    private func collection(_ scratch: Scratch) throws -> URL {
        let sizes = ["set/Zebra.txt": 70_000, "set/apple.TXT": 30_000, "set/b/zebra.txt": 1_000, "set/b/tool.exe": 400_000, "set/LIB.DLL": 90_001,
                     "set/setup.sys": 4, "set/rom.bin": 900_000, "set/rom.nes": 40_976, "set/noext": 5, "set/dot.": 77, "set/blå bær.zip": 1234,
                     "set/empty.txt": 0, "set/Also empty": 0, "set/b.c/read": 3_000]
        for (index, (name, size)) in sizes.sorted(by: { $0.key < $1.key }).enumerated() {
            let file = scratch.url.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try made(size, seed: UInt64(index + 1)).write(to: file)
        }
        _ = try scratch.folder("set/nothing here")
        return scratch.url.appendingPathComponent("set")
    }

    private func create(_ format: ArchiveFormat, _ source: URL, _ name: String) async throws -> Archive {
        let file = source.deletingLastPathComponent().appendingPathComponent(name)
        try await Archive.create(CreateRequest(sources: [source], destination: file, format: format))
        return Archive(url: file)
    }

    @Test(arguments: [ArchiveFormat.torrentZip, .torrent7z])
    func createChangeAndConvert(format: ArchiveFormat) async throws {
        let scratch = try Scratch(), source = try collection(scratch)
        let archive = try await create(format, source, "one." + format.fileExtension)
        let listing = try await archive.list()
        #expect(listing.formatName == format.title && listing.editFormat == format && listing.traits.contains { $0.hasPrefix("changed") } == false)
        #expect(listing.fileCount == 14)
        #expect(listing.entries.contains { $0.path == "set/blå bær.zip" })
        #expect(listing.entries.contains { $0.path == "set/nothing here" && $0.kind == .folder })
        try await archive.test()
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: listing, to: out)
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: out.appendingPathComponent("set").path))

        // Dates, permissions and where the files come from make no difference.
        chmod(out.appendingPathComponent("set/rom.bin").path, 0o755)
        let again = try await create(format, out.appendingPathComponent("set"), "again")
        #expect(try digest(again.url) == digest(archive.url))

        // Taking a file out and putting it back ends up where it started, by way of what the set would be without it.
        let start = try digest(archive.url)
        try await archive.delete(["set/b/tool.exe"], listing: listing)
        let fewer = try await archive.list()
        #expect(fewer.fileCount == 13 && fewer.editFormat == format)
        try FileManager.default.removeItem(at: out.appendingPathComponent("set/b/tool.exe"))
        #expect(try await digest(create(format, out.appendingPathComponent("set"), "fewer").url) == digest(archive.url))
        try await archive.add([source.appendingPathComponent("b/tool.exe")], into: "set/b", listing: fewer)
        #expect(try digest(archive.url) == start)

        // The way over another format makes no difference either.
        let plain = try await create(.zip, source, "plain.zip")
        let request = CreateRequest(sources: [], destination: scratch.url.appendingPathComponent("converted"), format: format)
        #expect(try await digest(plain.convert(request)[0]) == start)
    }

    /// The bytes must never change, whatever happens to zlib in macOS or to the compiler. The first is an archive that
    /// comes with the original program. The others are MacRAR's own, from when it matched every original it was compared with.
    @Test func bytesStayTheSame() async throws {
        let scratch = try Scratch()
        try scratch.file("test/file.my", "abc")
        let small = try await create(.torrent7z, scratch.url.appendingPathComponent("test"), "sample.7z")
        #expect(try digest(small.url) == "faded2f8e04c3962adf4a02b19abdef3c1946ab18ba7ac01257329e7276ff745")
        let source = try collection(scratch)
        #expect(try await digest(create(.torrentZip, source, "set.zip").url) == "6eb095ecef5afce50d5525b08920cd266b3b8d519339bceb1381b47163c52369")
        #expect(try await digest(create(.torrent7z, source, "set.7z").url) == "0f773511f7bb3a100044da9d5018b7b050d07e27e4e0492691b2cee550b743b5")
    }

    @Test(arguments: [ArchiveFormat.torrentZip, .torrent7z])
    func laterChangesAreNoticed(format: ArchiveFormat) async throws {
        let scratch = try Scratch(), source = try collection(scratch)
        let archive = try await create(format, source, "set." + format.fileExtension)
        var data = try Data(contentsOf: archive.url)
        if format == .torrentZip {
            data[data.count - 23 - 22] ^= 1 // in a name in the directory
        } else {
            data[data.count - 38] ^= 1
        }
        try data.write(to: archive.url)
        let listing = try await archive.list()
        #expect(listing.formatName == (format == .torrentZip ? "ZIP" : "7z"))
        #expect(listing.traits.contains("changed since \(format.title)"))
        #expect(listing.editFormat == (format == .torrentZip ? .zip : .sevenZip))
    }

    @Test func refusals() async throws {
        let scratch = try Scratch()
        let withLink = try scratch.sample()
        for format in [ArchiveFormat.torrentZip, .torrent7z] {
            await #expect(throws: ArchiveError.unsupported("\(format.title) can’t store links, and “trip/link” is one.")) {
                _ = try await create(format, withLink, "links")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: scratch.url.appendingPathComponent("links").path))
        let empty = try scratch.folder("empty")
        await #expect(throws: ArchiveError.self) { _ = try await create(.torrent7z, empty, "empty.7z") }
        #expect(try await create(.torrentZip, empty, "empty.zip").list().entries.map(\.path) == ["empty"])
        let a = try scratch.file("a", "1")
        func item(_ path: String) -> DiskItem { DiskItem(url: a, path: path, mode: S_IFREG, size: 1, modified: 0) }
        let output = scratch.url.appendingPathComponent("names")
        #expect(throws: ArchiveError.self) { try Torrent7zBackend.create([item("A"), item("a")], at: output, stop: StopFlag()) { _ in } }
        #expect(throws: ArchiveError.self) { try TorrentZip.create([item("a"), item("a")], at: output) { _ in } }
        try TorrentZip.create([item("a"), item("A")], at: output) { _ in }
        #expect(try await Archive(url: output).list().entries.map(\.path) == ["A", "a"])
        // A ZIP can have both names, but most disks can't, so nothing may be lost on the way.
        await #expect(throws: ArchiveError.self) {
            try await Archive(url: output).convert(CreateRequest(sources: [], destination: scratch.url.appendingPathComponent("x"), format: .sevenZip))
        }
    }

    @Test func names() {
        #expect(TorrentZip.encode("blå.txt").bytes == [0x62, 0x6C, 0x86, 0x2E, 0x74, 0x78, 0x74])
        #expect(TorrentZip.encode("bla\u{30A}.txt").bytes == TorrentZip.encode("blå.txt").bytes)
        #expect(TorrentZip.encode("日本") == ([UInt8]("日本".utf8), true))
    }

    /// A file that changes size, can't be read or is cancelled leaves nothing behind.
    @Test func interruptions() async throws {
        let scratch = try Scratch(), output = scratch.url.appendingPathComponent("out")
        let file = scratch.url.appendingPathComponent("tool.exe")
        try made(3_000_000, seed: 9).write(to: file)
        for size in [2_999_999, 3_000_001] as [Int64] {
            let item = DiskItem(url: file, path: "tool.exe", mode: S_IFREG, size: size, modified: 0)
            #expect(throws: ArchiveError.failed("“tool.exe” changed while it was being added. Try again.")) {
                try Torrent7zBackend.create([item], at: output, stop: StopFlag()) { _ in }
            }
        }
        let missing = DiskItem(url: scratch.url.appendingPathComponent("no"), path: "no.bin", mode: S_IFREG, size: 5, modified: 0)
        #expect(throws: ArchiveError.failed("“no.bin” couldn’t be packed: No such file or directory.")) {
            try Torrent7zBackend.create([missing], at: output, stop: StopFlag()) { _ in }
        }
        for format in [ArchiveFormat.torrentZip, .torrent7z] {
            let target = scratch.url.appendingPathComponent("cancelled")
            let task = Task { try await Archive.create(CreateRequest(sources: [file], destination: target, format: format)) }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }
}

/// Not part of the suite: set PACK to a folder and PACKED to where its archives should go.
@Suite struct TorrentByHand {
    @Test(.enabled(if: reference("PACK") != nil), arguments: ProcessInfo.processInfo.environment["FORMATS"]?.split(separator: ",").compactMap { ArchiveFormat(rawValue: String($0)) } ?? [.torrentZip, .torrent7z])
    func pack(format: ArchiveFormat) async throws {
        let target = try #require(reference("PACKED")).appendingPathComponent("made-\(format.rawValue)." + format.fileExtension)
        try await Archive.create(CreateRequest(sources: [try #require(reference("PACK"))], destination: target, format: format))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("MEMORY", format, usage.ru_maxrss >> 20, "MB")
        try await Archive(url: target).test()
        print("LISTING", try await Archive(url: target).list().formatName, try digest(target))
    }
}
