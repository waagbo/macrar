// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import CArchive
import Common
import SevenZip
import Foundation
import Testing
import AppKit
@testable import ArchiveKit

/// A scratch folder that is deleted with the test.
final class Scratch {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MacRAR-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    func folder(_ name: String) throws -> URL {
        let folder = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    func file(_ path: String, _ text: String) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A small project folder with the awkward cases in it.
    func sample() throws -> URL {
        let root = url.appendingPathComponent("trip")
        try file("trip/notes.txt", "pack the tent")
        try file("trip/sub/blå bær.txt", "blåbær")
        try file("trip/-dash.txt", "dash")
        try file("trip/run.sh", "#!/bin/sh\necho hi\n")
        try Data(repeating: 7, count: 700_000).write(to: root.appendingPathComponent("sub/big.bin"))
        try Data().write(to: root.appendingPathComponent("empty.txt"))
        chmod(root.appendingPathComponent("run.sh").path, 0o755)
        _ = try folder("trip/empty folder")
        symlink("notes.txt", root.appendingPathComponent("link").path)
        return root
    }
}

private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

@Sendable private func rarIsReady() async -> Bool { if case .ready = await RarTools.confirm() { true } else { false } }

private let installer = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("winrar-arm64-730.exe")

private func expectSample(at root: URL) throws {
    #expect(try text(root.appendingPathComponent("notes.txt")) == "pack the tent")
    #expect(try text(root.appendingPathComponent("sub/blå bær.txt")) == "blåbær")
    #expect(try text(root.appendingPathComponent("-dash.txt")) == "dash")
    #expect(try Data(contentsOf: root.appendingPathComponent("sub/big.bin")).count == 700_000)
    #expect(try Data(contentsOf: root.appendingPathComponent("empty.txt")).isEmpty)
    #expect(FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("run.sh").path))
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("empty folder").path))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("link").path) == "notes.txt")
}

@Suite struct RoundTrip {
    @Test(arguments: ArchiveFormat.allCases.filter { $0 != .rar && !$0.isExact })
    func createListTestExtract(format: ArchiveFormat) async throws {
        let scratch = try Scratch()
        let source = try scratch.sample()
        let file = scratch.url.appendingPathComponent("trip." + format.fileExtension)
        for level in CompressionLevel.allCases {
            var request = CreateRequest(sources: [source], destination: file, format: format)
            request.level = level
            #expect(try await Archive.create(request) == [file])

            let archive = Archive(url: file)
            let listing = try await archive.list()
            #expect(listing.editFormat == format)
            #expect(listing.fileCount == 7)
            #expect(!listing.isEncrypted)
            try await archive.test()

            let out = try scratch.folder("out-\(level)")
            let report = try await archive.extract(listing: listing, to: out)
            #expect(report.skippedUnsafe.isEmpty)
            #expect(try scratch.names(out) == ["trip"])
            try expectSample(at: out.appendingPathComponent("trip"))
        }
    }

    @Test func encryptedZip() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("secret.zip")
        var request = CreateRequest(sources: [try scratch.sample()], destination: file, format: .zip)
        request.password = "smørbrød 1"
        try await Archive.create(request)

        let listing = try await Archive(url: file).list()
        #expect(listing.isEncrypted)
        let out = try scratch.folder("out")
        await #expect(throws: ArchiveError.passwordRequired) {
            try await Archive(url: file).extract(listing: listing, to: out)
        }
        await #expect(throws: ArchiveError.wrongPassword) {
            try await Archive(url: file, password: "nope").extract(listing: listing, to: out)
        }
        #expect(try scratch.names(out).isEmpty, "a failed extraction leaves nothing behind")
        _ = try await Archive(url: file, password: "smørbrød 1").extract(listing: listing, to: out)
        try expectSample(at: out.appendingPathComponent("trip"))
    }

    @Test func singleCompressedFile() async throws {
        let scratch = try Scratch()
        let plain = try scratch.file("log.txt", "one line")
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = [plain.path]
        try gzip.run(); gzip.waitUntilExit()
        let archive = Archive(url: scratch.url.appendingPathComponent("log.txt.gz"))
        let listing = try await archive.list()
        #expect(listing.entries.map(\.path) == ["log.txt"])
        #expect(listing.editFormat == nil)
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: listing, to: out)
        #expect(try text(out.appendingPathComponent("log.txt")) == "one line")
    }

    @Test func finderZipKeepsMacMetadata() async throws {
        let scratch = try Scratch()
        let source = try scratch.file("doc/a.txt", "tagged")
        #expect(setxattr(source.path, "com.example.note", "hi", 2, 0, 0) == 0)
        let file = scratch.url.appendingPathComponent("doc.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent",
                           scratch.url.appendingPathComponent("doc").path, file.path]
        try ditto.run(); ditto.waitUntilExit()
        let archive = Archive(url: file)
        let listing = try await archive.list()
        #expect(!listing.entries.contains { $0.path.contains("__MACOSX") })
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: listing, to: out)
        #expect(try scratch.names(out) == ["doc"])
        #expect(getxattr(out.appendingPathComponent("doc/a.txt").path, "com.example.note", nil, 0, 0, 0) == 2)

        try await archive.add([try scratch.file("b.txt", "b")], listing: listing)
        let edited = try scratch.folder("edited")
        let after = try await archive.list()
        #expect(after.entries.map(\.path).sorted() == ["b.txt", "doc", "doc/a.txt"])
        _ = try await archive.extract(["doc"], listing: after, to: edited)
        #expect(getxattr(edited.appendingPathComponent("doc/a.txt").path, "com.example.note", nil, 0, 0, 0) == 2)
    }
}

@Suite struct Extraction {
    @Test func selectionLandsAtTopLevelAndNeverOverwrites() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.zip")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: .zip))
        let archive = Archive(url: file)
        let listing = try await archive.list()
        let out = try scratch.folder("out")
        try scratch.file("out/notes.txt", "mine")
        _ = try await archive.extract(["trip/notes.txt", "trip/sub", "trip/sub/big.bin"], listing: listing, to: out)
        #expect(try scratch.names(out) == ["notes 2.txt", "notes.txt", "sub"])
        #expect(try text(out.appendingPathComponent("notes.txt")) == "mine")
        #expect(try scratch.names(out.appendingPathComponent("sub")) == ["big.bin", "blå bær.txt"].sorted())
    }

    @Test func looseFilesGetTheirOwnFolder() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("loose.tar.gz")
        try await Archive.create(CreateRequest(
            sources: [try scratch.file("a.txt", "a"), try scratch.file("b.txt", "b")], destination: file, format: .tarGzip))
        let archive = Archive(url: file)
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: try await archive.list(), to: out)
        #expect(try scratch.names(out) == ["loose"])
        #expect(try scratch.names(out.appendingPathComponent("loose")) == ["a.txt", "b.txt"])
    }

    @Test func hostileEntriesStayInside() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("evil.tar")
        let outside = try scratch.folder("outside")
        let writer = try LibArchiveWriter(url: file, format: .tar, level: .normal, password: nil)
        func put(_ path: String) throws {
            let data = Data("owned".utf8)
            try writer.add(.init(path: path, mode: S_IFREG | 0o644, size: Int64(data.count))) { write in
                try data.withUnsafeBytes { try write($0) }
            }
        }
        try put("ok.txt")
        try put("../escape.txt")
        try put("a/../../escape2.txt")
        try writer.add(.init(path: "door", mode: S_IFLNK | 0o755, symlink: outside.path))
        try put("door/through.txt")
        try writer.add(.init(path: "up", mode: S_IFLNK | 0o755, symlink: "../../outside"))
        try writer.finish()

        let archive = Archive(url: file)
        let out = try scratch.folder("out")
        let report = try await archive.extract(listing: try await archive.list(), to: out)
        #expect(report.skippedUnsafe.contains("../escape.txt"))
        #expect(report.skippedUnsafe.contains("up"))
        #expect(try scratch.names(outside).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: scratch.url.appendingPathComponent("escape.txt").path))
        #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("escape.txt").path))
        #expect(try scratch.names(out) == ["evil"])
        #expect(try text(out.appendingPathComponent("evil/ok.txt")) == "owned")
    }

    @Test func downloadMarkIsPassedOn() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.zip")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: .zip))
        let mark = "0081;00000000;Test;"
        #expect(setxattr(file.path, "com.apple.quarantine", mark, mark.utf8.count, 0, 0) == 0)
        let archive = Archive(url: file)
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: try await archive.list(), to: out)
        #expect(Quarantine.value(of: out.appendingPathComponent("trip/run.sh")) != nil)
    }

    @Test func notAnArchive() async throws {
        let scratch = try Scratch()
        let file = try scratch.file("letter.txt", "Dear reader")
        await #expect(throws: ArchiveError.self) { try await Archive(url: file).list() }
    }

    @Test func truncatedArchiveFailsTest() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.tar.gz")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: .tarGzip))
        let data = try Data(contentsOf: file)
        try data.prefix(data.count / 2).write(to: file)
        await #expect(throws: ArchiveError.self) { try await Archive(url: file).test() }
    }
}

@Suite struct Editing {
    @Test(arguments: [ArchiveFormat.zip, .sevenZip, .tarXz, .tar])
    func addReplaceAndDelete(format: ArchiveFormat) async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip." + format.fileExtension)
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: format))
        let archive = Archive(url: file)
        try await archive.add([try scratch.file("new/notes.txt", "changed"), try scratch.file("new/extra.txt", "extra")],
                              into: "trip", listing: try await archive.list())
        try await archive.delete(["trip/sub"], listing: try await archive.list())
        let listing = try await archive.list()
        let paths = listing.entries.map(\.path)
        #expect(paths.filter { $0 == "trip/notes.txt" }.count == 1)
        #expect(paths.contains("trip/extra.txt"))
        #expect(!paths.contains { $0.hasPrefix("trip/sub") })
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: listing, to: out)
        #expect(try text(out.appendingPathComponent("trip/notes.txt")) == "changed")
        #expect(try scratch.names(scratch.url).filter { $0.hasPrefix(".MacRAR") }.isEmpty)
    }

    @Test func encryptedZipStaysEncrypted() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.zip")
        var request = CreateRequest(sources: [try scratch.sample()], destination: file, format: .zip)
        request.password = "pw"
        try await Archive.create(request)
        let extra = try scratch.file("extra.txt", "extra")
        let before = try Data(contentsOf: file)
        let listing = try await Archive(url: file).list()
        await #expect(throws: ArchiveError.passwordRequired) {
            try await Archive(url: file).add([extra], listing: listing)
        }
        await #expect(throws: ArchiveError.wrongPassword) {
            try await Archive(url: file, password: "bad").add([extra], listing: listing)
        }
        #expect(try Data(contentsOf: file) == before, "a failed change leaves the archive alone")
        try await Archive(url: file, password: "pw").add([extra], listing: listing)
        let after = try await Archive(url: file).list()
        #expect(after.entries.filter { $0.kind == .file }.allSatisfy { $0.isEncrypted || $0.size == 0 })
    }

    @Test func refusesToEmptyAnArchive() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("a.zip")
        try await Archive.create(CreateRequest(sources: [try scratch.file("a.txt", "a")], destination: file, format: .zip))
        let listing = try await Archive(url: file).list()
        await #expect(throws: ArchiveError.self) { try await Archive(url: file).delete(["a.txt"], listing: listing) }
    }
}

@Suite struct Paths {
    @Test func sanitize() {
        #expect(ArchivePath.sanitize("a/./b//c/") == "a/b/c")
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "."] { #expect(ArchivePath.sanitize(bad) == nil) }
    }
    @Test func links() {
        #expect(ArchivePath.linkStaysInside(path: "a/b/link", target: "../c"))
        #expect(!ArchivePath.linkStaysInside(path: "a/link", target: "../../c"))
        #expect(!ArchivePath.linkStaysInside(path: "link", target: "/etc"))
    }
    @Test func names() {
        #expect(ArchivePath.splitName("a.tar.gz") == ("a", ".tar.gz"))
        #expect(ArchivePath.splitName(".zshrc") == (".zshrc", ""))
        #expect(ArchivePath.baseName(of: URL(fileURLWithPath: "/x/photos.part01.rar")) == "photos")
    }
}

@Suite struct Rar {
    @Test func readsPercent() {
        #expect(RarTools.lastPercent(in: Data("foo  3%\u{8}\u{8} 42%\u{8}".utf8)) == 42)
        #expect(RarTools.lastPercent(in: Data("OK".utf8)) == nil)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: installer.path)))
    func opensTheWinRARInstaller() async throws {
        let scratch = try Scratch()
        let archive = Archive(url: installer)
        let listing = try await archive.list()
        #expect(listing.formatName == "RAR 5")
        #expect(listing.traits.contains("lock") && listing.editFormat == nil)
        #expect(listing.comment?.isEmpty == false)
        try await archive.test()
        let report = try await archive.extract(["ReadMe.txt", "WhatsNew.txt"], listing: listing, to: scratch.url)
        #expect(report.placed.map(\.lastPathComponent) == ["ReadMe.txt", "WhatsNew.txt"])
        for entry in listing.entries where ["ReadMe.txt", "WhatsNew.txt"].contains(entry.path) {
            let data = try Data(contentsOf: scratch.url.appendingPathComponent(entry.path))
            #expect(Int64(data.count) == entry.size)
        }
        await #expect(throws: ArchiveError.locked) { try await archive.delete(["ReadMe.txt"], listing: listing) }
    }

    @Test(.enabled("macOS hasn't approved the rar tool", rarIsReady))
    func createEditAndEncrypt() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.rar")
        var request = CreateRequest(sources: [try scratch.sample()], destination: file, format: .rar)
        request.password = "smørbrød 1"
        request.hidesNames = true
        request.recoveryPercent = 5
        #expect(try await Archive.create(request) == [file])
        await #expect(throws: ArchiveError.passwordRequired) { try await Archive(url: file).list() }
        await #expect(throws: ArchiveError.wrongPassword) { try await Archive(url: file, password: "bad").list() }
        let archive = Archive(url: file, password: "smørbrød 1")
        try await archive.add([try scratch.file("extra.txt", "extra")], listing: try await archive.list())
        try await archive.delete(["trip/sub/big.bin"], listing: try await archive.list())
        let listing = try await archive.list()
        #expect(listing.entries.contains { $0.path == "extra.txt" })
        #expect(!listing.entries.contains { $0.path == "trip/sub/big.bin" })
        let out = try scratch.folder("out")
        _ = try await archive.extract(["trip"], listing: listing, to: out)
        #expect(try text(out.appendingPathComponent("trip/sub/blå bær.txt")) == "blåbær")
    }

    @Test(.enabled("macOS hasn't approved the rar tool", rarIsReady))
    func splitVolumes() async throws {
        let scratch = try Scratch()
        let noise = scratch.url.appendingPathComponent("noise.bin")
        try Data((0..<2_500_000).map { _ in UInt8.random(in: 0...255) }).write(to: noise)
        var request = CreateRequest(sources: [noise], destination: scratch.url.appendingPathComponent("n.rar"), format: .rar)
        request.volumeMegabytes = 1
        let parts = try await Archive.create(request)
        #expect(parts.count == 3)
        let archive = Archive(url: parts[1])
        let listing = try await archive.list()
        #expect(listing.entries.map(\.path) == ["noise.bin"])
        #expect(listing.entries[0].size == 2_500_000)
        #expect((listing.entries[0].packedSize ?? 0) >= 2_500_000)
        #expect(listing.editFormat == nil, "split archives can't be changed")
        let out = try scratch.folder("out")
        _ = try await archive.extract(listing: listing, to: out)
        #expect(try Data(contentsOf: out.appendingPathComponent("noise.bin")) == Data(contentsOf: noise))
    }
}

@Suite struct Placing {
    /// An archive holding trip/a.txt and trip/b.txt, and a folder that already has its own trip/a.txt.
    private func setUp(_ scratch: Scratch) async throws -> (Archive, ArchiveListing, URL) {
        try scratch.file("trip/a.txt", "new a")
        try scratch.file("trip/b.txt", "new b")
        let file = scratch.url.appendingPathComponent("pack.zip")
        try await Archive.create(CreateRequest(sources: [scratch.url.appendingPathComponent("trip")],
                                               destination: file, format: .zip))
        try scratch.file("out/trip/a.txt", "old a")
        try scratch.file("out/trip/mine.txt", "mine")
        let archive = Archive(url: file)
        return (archive, try await archive.list(), scratch.url.appendingPathComponent("out"))
    }

    @Test func keepBoth() async throws {
        let scratch = try Scratch()
        let (archive, listing, out) = try await setUp(scratch)
        _ = try await archive.extract(listing: listing, to: out)
        #expect(try scratch.names(out) == ["trip", "trip 2"])
        #expect(try text(out.appendingPathComponent("trip/a.txt")) == "old a")
    }

    @Test func skipMergesButKeepsExistingFiles() async throws {
        let scratch = try Scratch()
        let (archive, listing, out) = try await setUp(scratch)
        let report = try await archive.extract(listing: listing, to: out, conflicts: .skip)
        #expect(report.skippedExisting.map(\.lastPathComponent) == ["a.txt"])
        #expect(try text(out.appendingPathComponent("trip/a.txt")) == "old a")
        #expect(try scratch.names(out.appendingPathComponent("trip")) == ["a.txt", "b.txt", "mine.txt"])
    }

    @Test func replaceLeavesOtherFilesAlone() async throws {
        let scratch = try Scratch()
        let (archive, listing, out) = try await setUp(scratch)
        _ = try await archive.extract(listing: listing, to: out, conflicts: .replace)
        #expect(try text(out.appendingPathComponent("trip/a.txt")) == "new a")
        #expect(try text(out.appendingPathComponent("trip/mine.txt")) == "mine")
    }

    @Test func replaceNeverSwapsAFolderForAFileOrFollowsLinks() async throws {
        let scratch = try Scratch()
        let (archive, listing, _) = try await setUp(scratch)
        try scratch.file("clash/a.txt/inside.txt", "keep")
        _ = try await archive.extract(["trip/a.txt"], listing: listing, to: scratch.url.appendingPathComponent("clash"),
                                      conflicts: .replace)
        #expect(try scratch.names(scratch.url.appendingPathComponent("clash")) == ["a 2.txt", "a.txt"])

        let elsewhere = try scratch.folder("elsewhere"), linked = try scratch.folder("linked")
        symlink(elsewhere.path, linked.appendingPathComponent("trip").path)
        _ = try await archive.extract(listing: listing, to: linked, conflicts: .replace)
        #expect(try scratch.names(elsewhere).isEmpty)
    }

    @Test func folderPolicy() async throws {
        let scratch = try Scratch()
        let (archive, listing, _) = try await setUp(scratch)
        let always = try scratch.folder("always")
        _ = try await archive.extract(listing: listing, to: always, folderPolicy: .always)
        #expect(try scratch.names(always) == ["pack"])
        #expect(try scratch.names(always.appendingPathComponent("pack")) == ["trip"])
    }
}

@Suite struct Tools {
    @Test(arguments: [ArchiveFormat.sevenZip, .tarXz, .zip])
    func convert(format: ArchiveFormat) async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.tar.gz")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: .tarGzip))
        let target = scratch.url.appendingPathComponent("made." + format.fileExtension)
        #expect(try await Archive(url: file).convert(CreateRequest(sources: [], destination: target, format: format)) == [target])
        let out = try scratch.folder("out")
        let made = Archive(url: target)
        _ = try await made.extract(listing: try await made.list(), to: out)
        try expectSample(at: out.appendingPathComponent("trip"))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try scratch.names(scratch.url).filter { $0.hasPrefix(".MacRAR") }.isEmpty)
    }

    /// Every part opens the whole set, so a set must be searched only once.
    @Test(arguments: [["Parts.7z.001", "Parts.7z.002", "Parts.7z.003"], ["Parts.part1.rar", "Parts.part2.rar", "Parts.part3.rar"],
                      ["OldStyle.rar", "OldStyle.r00", "OldStyle.r01"]])
    func searchReadsSplitArchivesOnce(parts: [String]) async throws {
        let scratch = try Scratch()
        for name in parts { try FileManager.default.copyItem(at: testArchives.appendingPathComponent(name), to: scratch.url.appendingPathComponent(name)) }
        let (stream, feed) = AsyncStream.makeStream(of: SearchHit.self)
        let summary = try await ArchiveSearch.run(in: scratch.url, query: "notes.txt", insideArchives: true) { feed.yield($0) }
        feed.finish()
        var hits: [SearchHit] = []
        for await hit in stream { hits.append(hit) }
        #expect(hits.map(\.url.lastPathComponent) == [parts[0]] && hits.map(\.entryPath) == ["Holiday/notes.txt"])
        #expect(summary.archivesRead == 1 && summary.unreadable.isEmpty)
    }

    @Test func searchLooksInsideArchives() async throws {
        let scratch = try Scratch()
        let source = try scratch.sample()
        let folder = try scratch.folder("box")
        try await Archive.create(CreateRequest(sources: [source], destination: folder.appendingPathComponent("trip.zip"), format: .zip))
        try scratch.file("box/deep/My Notes.txt", "x")
        try scratch.file("box/broken.zip", "not a zip")
        final class Hits: @unchecked Sendable {
            private let lock = NSLock(); private var all: [SearchHit] = []
            @Sendable func add(_ hit: SearchHit) { lock.withLock { all.append(hit) } }
            var names: [String] { lock.withLock { all.map { ($0.entryPath ?? $0.url.lastPathComponent) }.sorted() } }
        }
        let inside = Hits(), outside = Hits(), wild = Hits()
        let summary = try await ArchiveSearch.run(in: folder, query: "notes", insideArchives: true, onHit: inside.add)
        #expect(inside.names == ["My Notes.txt", "trip/notes.txt"])
        #expect(summary.archivesRead == 1 && summary.unreadable.map(\.lastPathComponent) == ["broken.zip"])
        _ = try await ArchiveSearch.run(in: folder, query: "notes", insideArchives: false, onHit: outside.add)
        #expect(outside.names == ["My Notes.txt"])
        _ = try await ArchiveSearch.run(in: folder, query: "*.SH", insideArchives: true, onHit: wild.add)
        #expect(wild.names == ["trip/run.sh"])
    }

    @Test(.enabled("macOS hasn't approved the rar tool", rarIsReady))
    func rarMaintenance() async throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("trip.rar")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: file, format: .rar))
        let archive = Archive(url: file)
        try await archive.setComment("Sommer på fjellet", listing: try await archive.list())
        #expect(try await archive.list().comment == "Sommer på fjellet")
        try await archive.addRecoveryData(percent: 10, listing: try await archive.list())
        #expect(try await archive.list().traits.contains("recovery record"))
        #expect(try await archive.repair() == nil, "a healthy archive needs no repair")

        // Overwrite some bytes in a copy that has recovery data, then rescue it.
        let noise = scratch.url.appendingPathComponent("noise.bin")
        try Data((0..<400_000).map { _ in UInt8.random(in: 0...255) }).write(to: noise)
        var request = CreateRequest(sources: [noise], destination: scratch.url.appendingPathComponent("hurt.rar"), format: .rar)
        request.recoveryPercent = 10
        let hurt = try await Archive.create(request)[0]
        var bytes = try Data(contentsOf: hurt)
        bytes.replaceSubrange(200_000..<200_064, with: Data(repeating: 0x58, count: 64))
        try bytes.write(to: hurt)
        await #expect(throws: ArchiveError.self) { try await Archive(url: hurt).test() }
        let repaired = try #require(try await Archive(url: hurt).repair())
        #expect(repaired.lastPathComponent == "hurt (repaired).rar")
        try await Archive(url: repaired).test()
        let saved = try scratch.folder("saved")
        _ = try await Archive(url: repaired).extract(listing: try await Archive(url: repaired).list(), to: saved)
        #expect(try Data(contentsOf: saved.appendingPathComponent("noise.bin")) == Data(contentsOf: noise))

        try await archive.lock(listing: try await archive.list())
        #expect(try await archive.list().editFormat == nil)
    }
}

// MARK: Archives made by RARLAB's and 7-Zip's own programs

private let testArchives = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("TestArchives")

@Suite struct Samples {
    private static let password = "macrar"

    private func expectHoliday(_ archive: Archive, _ scratch: Scratch, _ name: String) async throws {
        let listing = try await archive.list()
        #expect(listing.entries.filter { $0.kind == .file }.map(\.name).sorted() == ["beach.bin", "mountain.bin", "notes.txt", "plan.csv"], "\(name)")
        #expect(listing.totalSize >= 260_000, "\(name)")
        try await archive.test()
        let folder = try scratch.folder("out-" + name)
        let report = try await archive.extract(listing: listing, to: folder)
        #expect(report.placed.map(\.lastPathComponent) == ["Holiday"], "\(name)")
        let holiday = folder.appendingPathComponent("Holiday")
        #expect(try text(holiday.appendingPathComponent("notes.txt")).contains("blåbær"), "\(name)")
        #expect(try Data(contentsOf: holiday.appendingPathComponent("Photos/beach.bin")).count == 150_000, "\(name)")
        #expect(FileManager.default.isExecutableFile(atPath: holiday.appendingPathComponent("plan.csv").path), "\(name)")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: holiday.appendingPathComponent("link").path) == "notes.txt", "\(name)")
    }

    @Test(arguments: ["Parts.part1.rar", "Parts.part3.rar", "OldStyle.rar", "OldStyle.r00", "OldStyle.r01"])
    func splitRar(name: String) async throws {
        let scratch = try Scratch()
        let archive = Archive(url: testArchives.appendingPathComponent(name))
        try await expectHoliday(archive, scratch, name)
        #expect(try await archive.list().editFormat == nil)
    }

    @Test(arguments: ["Plain.7z", "Parts.7z.001", "Parts.7z.003"])
    func sevenZip(name: String) async throws {
        let scratch = try Scratch()
        let archive = Archive(url: testArchives.appendingPathComponent(name))
        try await expectHoliday(archive, scratch, name)
        #expect(try await archive.list().editFormat == (name == "Plain.7z" ? .sevenZip : nil))
    }

    @Test(arguments: ["Password.7z", "PasswordNotSolid.7z", "PasswordHiddenNames.7z", "Password.rar", "PasswordHiddenNames.rar"])
    func passwords(name: String) async throws {
        let scratch = try Scratch()
        let url = testArchives.appendingPathComponent(name)
        let hidesNames = name.contains("Hidden")
        if hidesNames {
            await #expect(throws: ArchiveError.passwordRequired) { try await Archive(url: url).list() }
            await #expect(throws: ArchiveError.wrongPassword) { try await Archive(url: url, password: "nope").list() }
        } else {
            #expect(try await Archive(url: url).list().isEncrypted)
        }
        await #expect(throws: ArchiveError.passwordRequired) { try await Archive(url: url).test() }
        await #expect(throws: ArchiveError.wrongPassword) { try await Archive(url: url, password: "nope").test() }
        let archive = Archive(url: url, password: Self.password)
        try await expectHoliday(archive, scratch, name)
        #expect(try await archive.list().traits.contains("encrypted headers") == hidesNames)
    }

    @Test(.enabled("macOS hasn't approved the rar tool", rarIsReady))
    func damagedRarIsRepaired() async throws {
        let scratch = try Scratch()
        let copy = scratch.url.appendingPathComponent("NeedsRepair.rar")
        try FileManager.default.copyItem(at: testArchives.appendingPathComponent("NeedsRepair.rar"), to: copy)
        await #expect { try await Archive(url: copy).test() } throws: { if case ArchiveError.damaged = $0 { true } else { false } }
        let fixed = try #require(try await Archive(url: copy).repair())
        try await expectHoliday(Archive(url: fixed), scratch, "repaired")
    }

    @Test func missingPartIsNamed() async throws {
        let scratch = try Scratch()
        for name in ["Parts.part1.rar", "Parts.part3.rar", "Parts.7z.001", "Parts.7z.002"] {
            try FileManager.default.copyItem(at: testArchives.appendingPathComponent(name), to: scratch.url.appendingPathComponent(name))
        }
        await #expect(throws: ArchiveError.partMissing("Parts.7z.003")) {
            try await Archive(url: scratch.url.appendingPathComponent("Parts.7z.001")).list()
        }
        await #expect(throws: ArchiveError.partMissing("Parts.part2.rar")) {
            try await Archive(url: scratch.url.appendingPathComponent("Parts.part1.rar")).test()
        }
        try FileManager.default.removeItem(at: scratch.url.appendingPathComponent("Parts.part1.rar"))
        await #expect(throws: ArchiveError.partMissing("Parts.part1.rar")) {
            try await Archive(url: scratch.url.appendingPathComponent("Parts.part3.rar")).test()
        }
        try FileManager.default.copyItem(at: testArchives.appendingPathComponent("OldStyle.rar"), to: scratch.url.appendingPathComponent("OldStyle.rar"))
        await #expect(throws: ArchiveError.partMissing("OldStyle.r00")) {
            try await Archive(url: scratch.url.appendingPathComponent("OldStyle.rar")).list()
        }
    }
}

@Suite struct SevenZipWriting {
    /// 7-Zip's own program, if the environment points to one. It isn't needed to use MacRAR.
    static let reference = ProcessInfo.processInfo.environment["SEVENZIP"]

    private func referenceAccepts(_ url: URL, password: String?) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.reference!)
        // It asks for the password on standard input. That avoids arguments, because Process changes how accented letters are encoded in arguments.
        process.arguments = ["t", "-bso0", "-bsp0", url.path]
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        // It may already be done if it didn't need a password. What counts is how it ends.
        try? input.fileHandleForWriting.write(contentsOf: Data(((password ?? "") + "\n").utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    @Test(arguments: [nil, "blåbær 🫐"], [false, true])
    func createChangeAndSplit(password: String?, hidesNames: Bool) async throws {
        guard password != nil || !hidesNames else { return }
        let scratch = try Scratch()
        let source = try scratch.sample()
        try scratch.file("trip/emoji 🏕 name.txt", "camp")
        let url = scratch.url.appendingPathComponent("trip.7z")
        var request = CreateRequest(sources: [source], destination: url, format: .sevenZip)
        request.password = password
        request.hidesNames = hidesNames
        try await Archive.create(request)

        let archive = Archive(url: url, password: password)
        var listing = try await archive.list()
        #expect(listing.isEncrypted == (password != nil))
        #expect(listing.traits.contains("encrypted headers") == hidesNames)
        #expect(listing.entries.contains { $0.path == "trip/emoji 🏕 name.txt" })
        _ = try await archive.extract(listing: listing, to: try scratch.folder("first"))
        try expectSample(at: scratch.url.appendingPathComponent("first/trip"))
        if Self.reference != nil {
            #expect(try referenceAccepts(url, password: password))
            if password != nil { #expect(try !referenceAccepts(url, password: "nope")) }
        }

        // A wrong password must not leave a mix of two passwords behind.
        let extra = try scratch.file("extra.txt", "one more")
        if password != nil {
            let before = try Data(contentsOf: url)
            await #expect(throws: ArchiveError.wrongPassword) {
                try await Archive(url: url, password: "nope").add([extra], listing: listing)
            }
            #expect(try Data(contentsOf: url) == before)
        }
        try await archive.add([extra], into: "trip/sub", listing: listing)
        listing = try await archive.list()
        try await archive.delete(["trip/notes.txt", "trip/link"], listing: listing)
        listing = try await archive.list()
        let paths = Set(listing.entries.map(\.path))
        #expect(paths.contains("trip/sub/extra.txt") && paths.contains("trip/sub/blå bær.txt") && !paths.contains("trip/notes.txt"))
        #expect(listing.entries.filter { $0.kind == .file && $0.size != 0 }.allSatisfy { $0.isEncrypted == (password != nil) })
        #expect(listing.traits.contains("encrypted headers") == hidesNames)
        try await archive.test()
        if Self.reference != nil { #expect(try referenceAccepts(url, password: password)) }
    }

    @Test func splitSetIsReadBack() async throws {
        let scratch = try Scratch()
        let noise = scratch.url.appendingPathComponent("noise.bin")
        try Data((0..<2_500_000).map { _ in UInt8.random(in: 0...255) }).write(to: noise)
        var request = CreateRequest(sources: [noise], destination: scratch.url.appendingPathComponent("noise.7z"), format: .sevenZip)
        request.volumeMegabytes = 1
        let made = try await Archive.create(request)
        #expect(made.map(\.lastPathComponent) == ["noise.7z.001", "noise.7z.002", "noise.7z.003"])
        let archive = Archive(url: made[1])
        _ = try await archive.extract(listing: try await archive.list(), to: try scratch.folder("out"))
        #expect(try Data(contentsOf: scratch.url.appendingPathComponent("out/noise.bin")) == Data(contentsOf: noise))
        if Self.reference != nil { #expect(try referenceAccepts(made[0], password: nil)) }
    }

    @Test func damageAndCancellation() async throws {
        let scratch = try Scratch()
        let copy = scratch.url.appendingPathComponent("bad.7z")
        var bytes = try Data(contentsOf: testArchives.appendingPathComponent("Plain.7z"))
        bytes.replaceSubrange(100_000..<100_050, with: Data(repeating: 1, count: 50))
        try bytes.write(to: copy)
        await #expect { try await Archive(url: copy).test() } throws: { if case ArchiveError.damaged = $0 { true } else { false } }
        let listing = try await Archive(url: copy).list()
        let out = try scratch.folder("out")
        await #expect(throws: ArchiveError.self) { try await Archive(url: copy).extract(listing: listing, to: out) }
        #expect(try scratch.names(out).isEmpty, "nothing half-finished is left behind")

        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Archive(url: testArchives.appendingPathComponent("Plain.7z")).test()
        }
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    /// 7z entries that try to escape, written with the engine itself because 7zz refuses to.
    @Test func hostileNamesStayInside() async throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("evil.7z")
        let payload = try scratch.file("payload.txt", "gotcha")
        try scratch.writeSevenZip(url, [
            ("../escaped.txt", nil, payload), ("/tmp/macrar-absolute.txt", nil, payload),
            ("out", "..", nil), ("out/through-link.txt", nil, payload), ("fine.txt", nil, payload), ("up", "../..", nil),
        ])
        let out = try scratch.folder("target/inner")
        let archive = Archive(url: url)
        let report = try await archive.extract(listing: try await archive.list(), to: out, folderPolicy: .never)
        #expect(Set(report.skippedUnsafe).isSuperset(of: ["../escaped.txt", "/tmp/macrar-absolute.txt", "up"]))
        #expect(try scratch.names(scratch.url.appendingPathComponent("target")) == ["inner"])
        #expect(!FileManager.default.fileExists(atPath: "/tmp/macrar-absolute.txt"))
        #expect(try text(out.appendingPathComponent("fine.txt")) == "gotcha")
    }
}

extension Scratch {
    /// Writes a 7z with exactly these names: (name in the archive, link target, file to store).
    func writeSevenZip(_ output: URL, _ entries: [(String, String?, URL?)]) throws {
        var keep: [UnsafeMutablePointer<CChar>] = []
        defer { keep.forEach { free($0) } }
        func c(_ text: String) -> UnsafePointer<CChar> { keep.append(strdup(text)); return UnsafePointer(keep.last!) }
        let items = entries.map { name, link, file in
            SZItem(keep: -1, path: c(name), source: file.map { c($0.path) }, link: link.map(c),
                   size: UInt64((try? file?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0), modified: 1_700_000_000,
                   mode: UInt32(link == nil ? S_IFREG | 0o644 : S_IFLNK | 0o777))
        }
        var options = SZOptions(level: 1, password: nil, hidesNames: false)
        var calls = SZCallbacks(context: nil, open: nil, finish: nil, progress: { _, _, _ in true })
        try #require(sz_write(nil, output.path, items, UInt32(items.count), &options, &calls) == SZ_SUCCESS)
    }
}

@Suite struct FinderMenuNames {
    @Test func archiveNames() {
        for name in ["a.rar", "a.PART2.rar", "a.r00", "a.s13", "a.7z", "a.7z.001", "a.tar.gz"] { #expect(ArchiveName.isArchive(name), "\(name)") }
        for name in ["a.txt", "a", "a.001", "a.r0", "rar"] { #expect(!ArchiveName.isArchive(name), "\(name)") }
        #expect(["a.part03.rar", "a.r00", "a.7z.012", "a.b.tar.gz"].map(ArchiveName.base) == ["a", "a", "a", "a.b"])
        #expect(["a.part03.rar", "a.r00", "a.7z.012", "a.zip"].map(ArchiveName.firstVolume) == ["a.part01.rar", "a.rar", "a.7z.001", "a.zip"])
    }

    @Test func distinctArchives() {
        let parts = ["Parts.part1.rar", "Parts.part2.rar", "OldStyle.r01", "OldStyle.rar", "Parts.7z.002"]
        #expect(Archive.distinct(parts.map(testArchives.appendingPathComponent)).map(\.lastPathComponent)
            == ["Parts.part1.rar", "OldStyle.rar", "Parts.7z.001"])
    }

    @Test func requestsWorkOnceAndOnlyThroughThePasteboard() throws {
        let request = FinderRequest(action: .extractHere, paths: ["/tmp/a.zip"])
        let link = try #require(request.post())
        #expect(!link.absoluteString.contains("a.zip"))
        #expect(FinderRequest.take(link) == request)
        #expect(FinderRequest.take(link) == nil)
        #expect(FinderRequest.take(URL(string: "macrar://finder/\(UUID().uuidString)")!) == nil)
        #expect(FinderRequest.take(URL(string: "macrar://finder/extractHere?path=/tmp/a.zip")!) == nil)
        #expect(FinderRequest.take(try #require(FinderRequest(action: .open, paths: ["relative.zip"]).post())) == nil)
    }
}

@Suite struct RarInstalling {
    @Test func newestPackageForThisMac() throws {
        let html = """
        <a href="/rar/rarmacos-x64-730.tar.gz">Intel</a> <a href="/rar/rarmacos-arm64-712.tar.gz">old</a>
        <a href="https://evil.example/rar/rarmacos-arm64-730.tar.gz">new</a> <a href="/rar/rarlinux-x64-740.tar.gz">Linux</a>
        """
        let arm = try #require(RarInstaller.package(in: html, machine: "arm64"))
        #expect(arm.version == "7.30")
        #expect(arm.url.absoluteString == "https://www.rarlab.com/rar/rarmacos-arm64-730.tar.gz", "the address never comes from the page")
        #expect(RarInstaller.package(in: html, machine: "x64")?.url.lastPathComponent == "rarmacos-x64-730.tar.gz")
        #expect(RarInstaller.package(in: "<p>Nothing here</p>", machine: "arm64") == nil)
    }

    /// Builds a stand-in for RARLAB's package. The "programs" are copies of /usr/bin/true.
    private func package(in scratch: Scratch, leavingOut missing: String? = nil) throws -> Data {
        let folder = try scratch.folder("pack/rar")
        for name in ["rar", "unrar"] where name != missing {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: folder.appendingPathComponent(name))
        }
        if missing != "license.txt" { try scratch.file("pack/rar/license.txt", "Licence text") }
        let output = scratch.url.appendingPathComponent("rar.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", output.path, "-C", scratch.url.appendingPathComponent("pack").path, "rar"]
        try tar.run()
        tar.waitUntilExit()
        return try Data(contentsOf: output)
    }

    @Test func installsAndReplacesWholePackage() throws {
        let scratch = try Scratch()
        let folder = scratch.url.appendingPathComponent("Library/MacRAR/RAR")
        let data = try package(in: scratch)
        let first = try RarInstaller.unpack(data, version: "7.30")
        #expect(first.licence == "Licence text")
        #expect(!FileManager.default.fileExists(atPath: folder.path), "nothing is installed before the licence is accepted")
        try RarInstaller.install(first, in: folder)
        #expect(try scratch.names(folder) == ["license.txt", "rar", "unrar"])
        #expect(getxattr(folder.appendingPathComponent("rar").path, "com.apple.quarantine", nil, 0, 0, 0) > 0, "macOS still gets to check it")
        try scratch.file("Library/MacRAR/RAR/leftover.txt", "old")
        try RarInstaller.install(try RarInstaller.unpack(data, version: "7.31"), in: folder)
        #expect(try scratch.names(folder) == ["license.txt", "rar", "unrar"])
    }

    @Test(arguments: ["rar", "unrar", "license.txt"])
    func refusesAnIncompletePackage(missing: String) throws {
        let scratch = try Scratch()
        let data = try package(in: scratch, leavingOut: missing)
        #expect(throws: ArchiveError.self) { try RarInstaller.unpack(data, version: "7.30") }
        #expect(throws: (any Error).self) { try RarInstaller.unpack(Data("<html>".utf8), version: "7.30") }
    }

    /// Reads RARLAB's page but downloads no package. Off unless asked for, so tests work offline.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ONLINE"] != nil))
    func livePageListsAPackage() async throws {
        let package = try await RarInstaller.findPackage()
        print("LIVE PAGE:", package.version, package.url)
        var request = URLRequest(url: package.url)
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        print("LIVE HEAD:", (response as? HTTPURLResponse)?.statusCode ?? 0, response.expectedContentLength)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }
}

@Suite struct FinderMenuContents {
    private func urls(_ names: String...) -> [URL] { names.map { URL(fileURLWithPath: "/tmp/" + $0, isDirectory: $0.hasSuffix("/")) } }

    @Test func offersTheRightCommands() {
        let one = FinderMenuItem.items(for: urls("Trip.part1.rar", "Trip.part2.rar"))
        #expect(one.map(\.title) == ["Extract to…", "Extract Here", "Extract to “Trip/”", "MacRAR"])
        #expect(one.last?.submenu.map(\.title) == ["Open in MacRAR", "Test Archive", "Add to Archive…"])
        #expect(FinderMenuItem.items(for: urls("a.zip", "b.7z")).map(\.title)[2] == "Extract Each to Its Own Folder")
        for other in [urls("notes.txt"), urls("a.zip", "notes.txt"), urls("Backup.rar/")] {
            #expect(FinderMenuItem.items(for: other).map(\.action) == [.pack])
        }
        #expect(FinderMenuItem.items(for: []).isEmpty)
        #expect(Set(one.flatMap { [$0] + $0.submenu }.compactMap(\.action)) == Set(FinderRequest.Action.allCases), "every action is reachable")
        for item in one.flatMap({ [$0] + $0.submenu }) {
            #expect(NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) != nil, "\(item.symbol)")
        }
    }
}

// MARK: Reading RAR

@Suite struct ReadingRar {
    private static let date = Date(timeIntervalSince1970: 1_276_597_800)

    /// Today's `rar` only makes RAR 5 archives, so this puts together an old one. Nothing in it is compressed.
    private struct Rar4 {
        private var data = Data("Rar!\u{1A}\u{07}\0".utf8)

        init() { data += Self.block(0x73, flags: 0, Data(count: 6)) }

        /// `mode` is a Unix mode, or Windows attributes if `isWindows` is set.
        mutating func add(_ name: String, _ text: String = "", mode: Int = 0o100644, isWindows: Bool = false, checksum: UInt32? = nil) {
            let contents = Data(text.utf8), isFolder = isWindows ? mode & 0x10 != 0 : mode & 0o170000 == 0o040000
            var fields = Self.bytes(contents.count, 4) + Self.bytes(contents.count, 4) + Self.bytes(isWindows ? 2 : 3, 1)
            fields += Self.bytes(Int(checksum ?? Self.crc(contents)), 4)
            var time = tm(), seconds = time_t(ReadingRar.date.timeIntervalSince1970)
            localtime_r(&seconds, &time)
            let day = (time.tm_year - 80) << 9 | (time.tm_mon + 1) << 5 | time.tm_mday
            fields += Self.bytes(Int(time.tm_hour << 11 | time.tm_min << 5 | time.tm_sec / 2), 2) + Self.bytes(Int(day), 2)
            fields += Self.bytes(29, 1) + Self.bytes(0x30, 1) + Self.bytes(name.utf8.count, 2) + Self.bytes(mode, 4)
            data += Self.block(0x74, flags: 0x8000 | (isFolder ? 0xE0 : 0) | 0x200, fields + Data(name.utf8)) + contents
        }

        func write(to url: URL) throws { try (data + Self.block(0x7B, flags: 0x4000, Data())).write(to: url) }

        private static func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        private static func crc(_ data: Data) -> UInt32 {
            ~data.reduce(~UInt32(0)) { crc, byte in (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in value >> 1 ^ (value & 1 == 0 ? 0 : 0xEDB8_8320) } }
        }
        private static func block(_ type: Int, flags: Int, _ body: Data) -> Data {
            let header = bytes(type, 1) + bytes(flags, 2) + bytes(7 + body.count, 2) + body
            return bytes(Int(crc(header) & 0xFFFF), 2) + header
        }
    }

    @Test func oldFormat() async throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("old.rar")
        var rar = Rar4()
        rar.add("trip", mode: 0o040755)
        rar.add("trip/blå bær.txt", "blåbær")
        rar.add("trip/run.sh", "#!/bin/sh\n", mode: 0o100755)
        rar.add("trip/link", "run.sh", mode: 0o120777)
        rar.add("trip\\windows.txt", "from Windows", mode: 0x20, isWindows: true)
        try rar.write(to: url)
        let archive = Archive(url: url), listing = try await archive.list()
        #expect(listing.formatName == "RAR 4" && listing.traits.isEmpty && listing.editFormat == .rar)
        #expect(listing.entries.map(\.path) == ["trip", "trip/blå bær.txt", "trip/run.sh", "trip/link", "trip/windows.txt"])
        #expect(listing.entries.map(\.kind) == [.folder, .file, .file, .symlink, .file])
        #expect(listing.entries.allSatisfy { $0.modified == Self.date })
        try await archive.test()
        let out = try scratch.folder("out")
        #expect(try await archive.extract(listing: listing, to: out).skippedUnsafe.isEmpty)
        #expect(try text(out.appendingPathComponent("trip/blå bær.txt")) == "blåbær")
        #expect(try text(out.appendingPathComponent("trip/windows.txt")) == "from Windows")
        #expect(FileManager.default.isExecutableFile(atPath: out.appendingPathComponent("trip/run.sh").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent("trip/link").path) == "run.sh")
        #expect(try scratch.names(out.appendingPathComponent("trip")).count == 4, "nothing is left over from reading the link")
    }

    @Test func hostileEntriesStayInside() async throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("hostile.rar")
        var rar = Rar4()
        for name in ["../evil.txt", "/evil.txt", "a/../../evil.txt"] { rar.add(name, "evil") }
        for (name, target) in [("up", "../../outside"), ("root", "/etc/hosts"), ("door", "..")] { rar.add(name, target, mode: 0o120777) }
        rar.add("door/through.txt", "evil")
        rar.add("fine.txt", "fine")
        try rar.write(to: url)
        let out = try scratch.folder("deep/out")
        let archive = Archive(url: url)
        let report = try await archive.extract(listing: try await archive.list(), to: out, folderPolicy: .never)
        #expect(report.skippedUnsafe == ["../evil.txt", "/evil.txt", "a/../../evil.txt", "up", "root", "door"])
        #expect(try scratch.names(out) == ["door", "fine.txt"])
        #expect(try scratch.names(scratch.url.appendingPathComponent("deep")) == ["out"])
        #expect(try scratch.names(scratch.url) == ["deep", "hostile.rar"])
    }

    @Test func damageIsFoundAndNothingIsLeftBehind() async throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("bad.rar")
        var rar = Rar4()
        rar.add("good.txt", "good")
        rar.add("bad.txt", "bad", checksum: 1)
        try rar.write(to: url)
        let archive = Archive(url: url), listing = try await archive.list(), out = try scratch.folder("out")
        await #expect(throws: ArchiveError.damaged("“bad.txt” doesn’t match its checksum.")) { try await archive.test() }
        await #expect(throws: ArchiveError.self) { try await archive.extract(listing: listing, to: out) }
        #expect(try scratch.names(out).isEmpty)
        _ = try await archive.extract(["good.txt"], listing: listing, to: out)
        #expect(try scratch.names(out) == ["good.txt"])
        // A sound archive that stops too soon, down to nothing but its first few bytes.
        let whole = try Data(contentsOf: testArchives.appendingPathComponent("Password.rar"))
        for length in [7, 8, 20, 25, 60, 300, 5000, whole.count / 2, whole.count - 1] {
            try whole.prefix(length).write(to: url)
            await #expect(throws: ArchiveError.self, "\(length) bytes") { try await Archive(url: url, password: "macrar").test() }
        }
    }

    /// Links.rar stores one file for real. The others are copies of it, or hard links to it.
    @Test(arguments: ["copy.bin", "hard link.bin", "original.bin"])
    func filesThatStandForOthers(name: String) async throws {
        let scratch = try Scratch()
        let archive = Archive(url: testArchives.appendingPathComponent("Links.rar")), listing = try await archive.list()
        #expect(listing.entries.filter { ($0.packedSize ?? 0) > 1000 }.count == 1)
        let one = try scratch.folder("one"), all = try scratch.folder("all")
        let report = try await archive.extract(["Links/" + name], listing: listing, to: one)
        #expect(report.skippedUnsafe.isEmpty)
        #expect(try scratch.names(one) == [name])
        _ = try await archive.extract(listing: listing, to: all)
        let expected = try Data(contentsOf: all.appendingPathComponent("Links/original.bin"))
        #expect(expected.count == 20_000)
        #expect(try Data(contentsOf: one.appendingPathComponent(name)) == expected)
        #expect(try Data(contentsOf: all.appendingPathComponent("Links/" + name)) == expected)
        func file(_ name: String) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: all.appendingPathComponent("Links/" + name).path)[.systemFileNumber] as? Int
        }
        #expect(try file("hard link.bin") == file("original.bin") && file("copy.bin") != file("original.bin"))
    }

    /// UnRAR has one error state for the whole program, which mustn't leak from one archive to another.
    @Test func archivesDoNotDisturbEachOther() async throws {
        await withTaskGroup(of: Void.self) { group in
            for round in 0..<60 {
                group.addTask {
                    let (name, password): (String, String?) = [("Parts.part1.rar", nil), ("NeedsRepair.rar", nil), ("PasswordHiddenNames.rar", "wrong"),
                                                               ("Password.rar", "macrar"), ("Password.rar", nil), ("OldStyle.rar", nil)][round % 6]
                    var problem: ArchiveError?
                    do { try await Archive(url: testArchives.appendingPathComponent(name), password: password).test() } catch { problem = error as? ArchiveError }
                    switch round % 6 {
                    case 1: #expect({ if case .damaged = problem { true } else { false } }(), "\(String(describing: problem))")
                    case 2: #expect(problem == .wrongPassword)
                    case 4: #expect(problem == .passwordRequired)
                    default: #expect(problem == nil, "\(name)")
                    }
                }
            }
        }
    }

    @Test func canBeCancelled() async throws {
        let scratch = try Scratch(), out = try scratch.folder("out")
        let archive = Archive(url: testArchives.appendingPathComponent("Parts.part1.rar")), listing = try await archive.list()
        let task = Task { try await archive.extract(listing: listing, to: out) { _ in withUnsafeCurrentTask { $0?.cancel() } } }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try scratch.names(out).isEmpty)
    }

    @Test(arguments: [["Parts.part1.rar", "Parts.part2.rar", "Parts.part3.rar"], ["OldStyle.rar", "OldStyle.r00", "OldStyle.r01"],
                      ["Parts.7z.001", "Parts.7z.002", "Parts.7z.003"], ["Plain.7z"]])
    func sizeCountsEveryPart(names: [String]) async throws {
        let size = try names.reduce(Int64(0)) { try $0 + Int64(Data(contentsOf: testArchives.appendingPathComponent($1)).count) }
        #expect(try await Archive(url: testArchives.appendingPathComponent(names[0])).list().sizeOnDisk == size)
    }

    @Test func readsTheComment() async throws {
        #expect(try await Archive(url: testArchives.appendingPathComponent("Links.rar")).list().comment == "Three names,\none file. Blåbær!")
    }
}

/// Opening never needs RARLAB's `rar`. The rest says so if it isn't there.
@Suite struct MissingTools {
    @Test func onlyMakingAndMendingNeedRar() async throws {
        let scratch = try Scratch()
        let copy = scratch.url.appendingPathComponent("Password.rar")
        try FileManager.default.copyItem(at: testArchives.appendingPathComponent("Password.rar"), to: copy)
        let archive = Archive(url: copy, password: "macrar"), file = try scratch.file("new.txt", "new")
        try await RarTools.$folders.withValue([]) {
            let listing = try await archive.list()
            try await archive.test()
            #expect(try await archive.extract(listing: listing, to: try scratch.folder("out")).placed.count == 1)
            await #expect(throws: ArchiveError.rarMissing) { _ = try await archive.repair() }
            await #expect(throws: ArchiveError.rarMissing) { try await archive.add([file], listing: listing) }
            await #expect(throws: ArchiveError.rarMissing) { try await archive.delete(["Holiday/notes.txt"], listing: listing) }
            await #expect(throws: ArchiveError.rarMissing) {
                try await Archive.create(CreateRequest(sources: [file], destination: scratch.url.appendingPathComponent("new.rar"), format: .rar))
            }
        }
    }

    @Test func blockedToolIsNamed() async throws {
        let scratch = try Scratch()
        let tool = try scratch.file("rar", "not a real tool")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        Quarantine.apply(Data("0081;0;Test;".utf8), toTree: tool)
        await RarTools.$folders.withValue([scratch.url.path]) {
            await #expect(throws: ArchiveError.rarBlocked(path: tool.path)) {
                _ = try await Archive(url: testArchives.appendingPathComponent("NeedsRepair.rar")).repair()
            }
        }
    }
}

@Suite struct NoAccess {
    /// Being kept out isn't damage, and MacRAR shouldn't say it is.
    @Test(arguments: ["Password.rar", "Plain.7z", "Plain.tar.zst", "Parts.part1.rar", "Parts.7z.001"], [false, true])
    func isNotCalledDamage(name: String, laterPart: Bool) async throws {
        let scratch = try Scratch()
        let later = ["Parts.part1.rar": ["Parts.part2.rar", "Parts.part3.rar"], "Parts.7z.001": ["Parts.7z.002", "Parts.7z.003"]][name] ?? []
        if laterPart, later.isEmpty { return }
        for part in [name] + later { try FileManager.default.copyItem(at: testArchives.appendingPathComponent(part), to: scratch.url.appendingPathComponent(part)) }
        let locked = laterPart ? later[0] : name
        chmod(scratch.url.appendingPathComponent(locked).path, 0)
        let archive = Archive(url: scratch.url.appendingPathComponent(name))
        await #expect(throws: ArchiveError.notAllowed(locked)) { try await archive.list() }
        await #expect(throws: ArchiveError.notAllowed(locked)) { try await archive.test() }
    }

    @Test func missingFileIsNotCalledDamaged() async throws {
        let scratch = try Scratch()
        await #expect { try await Archive(url: scratch.url.appendingPathComponent("gone.rar")).list() } throws: {
            if case ArchiveError.failed = $0 { true } else { false }
        }
    }
}

// MARK: Self-extracting programs

@Suite struct SelfExtracting {
    /// The least that counts as a Windows program, with every signature inside it as a decoy.
    private static func program(decoys: Bool = true) -> Data {
        func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        var data = Data("MZ".utf8) + Data(count: 0x3A) + bytes(0x40, 4)
        data += Data("PE\0\0".utf8) + bytes(0x14C, 2) + bytes(1, 2) + Data(count: 12) + bytes(0, 2) + bytes(0x102, 2)
        data += Data(".text\0\0\0".utf8) + bytes(1536, 4) + bytes(4096, 4) + bytes(1536, 4) + bytes(512, 4) + Data(count: 16)
        data += Data(count: 512 - data.count)
        var code = Data(count: 1536)
        if decoys {
            for (index, kind) in SelfExtractor.Kind.allCases.enumerated() {
                code.replaceSubrange(100 * (index + 1)..<100 * (index + 1) + kind.signature.count, with: kind.signature)
            }
        }
        return data + code
    }

    private func make(_ archive: URL, in scratch: Scratch, settings: String = "", decoys: Bool = true) throws -> URL {
        let url = scratch.url.appendingPathComponent("setup.exe")
        try (Self.program(decoys: decoys) + Data(settings.utf8) + Data(contentsOf: archive)).write(to: url)
        return url
    }

    private func expectReadOnly(_ url: URL, _ scratch: Scratch, files: Int, password: String? = nil) async throws {
        #expect(Archive.looksLikeArchive(url))
        let archive = Archive(url: url, password: password)
        let listing = try await archive.list()
        #expect(listing.fileCount == files)
        #expect(listing.editFormat == nil)
        #expect(listing.traits.contains("SFX"))
        try await archive.test()
        let report = try await archive.extract(listing: listing, to: try scratch.folder("out"), folderPolicy: .always)
        #expect(report.placed.map(\.lastPathComponent) == ["setup"])
        let before = try Data(contentsOf: url)
        await #expect(throws: ArchiveError.self) { try await archive.delete([listing.entries[0].path], listing: listing) }
        #expect(try Data(contentsOf: url) == before)
    }

    @Test(arguments: ["", ";!@Install@!UTF-8!\nTitle=\"Trip\"\n;!@InstallEnd@!"])
    func sevenZip(settings: String) async throws {
        let scratch = try Scratch()
        try await expectReadOnly(try make(testArchives.appendingPathComponent("Plain.7z"), in: scratch, settings: settings), scratch, files: 5)
    }

    @Test func zip() async throws {
        let scratch = try Scratch()
        let zip = scratch.url.appendingPathComponent("trip.zip")
        try await Archive.create(CreateRequest(sources: [try scratch.sample()], destination: zip, format: .zip))
        let files = try await Archive(url: zip).list().fileCount
        try await expectReadOnly(try make(zip, in: scratch), scratch, files: files)
    }

    @Test func rar() async throws {
        let scratch = try Scratch()
        try await expectReadOnly(try make(testArchives.appendingPathComponent("Password.rar"), in: scratch, decoys: false),
                                 scratch, files: 5, password: "macrar")
    }

    @Test func passwordIsAskedFor() async throws {
        let scratch = try Scratch()
        let url = try make(testArchives.appendingPathComponent("Password.7z"), in: scratch)
        await #expect(throws: ArchiveError.passwordRequired) { try await Archive(url: url).test() }
        try await Archive(url: url, password: "macrar").test()
    }

    @Test func ordinaryProgramIsNotAnArchive() async throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("game.exe")
        try Self.program().write(to: url)
        #expect(!Archive.looksLikeArchive(url))
        await #expect(throws: ArchiveError.self) { _ = try await Archive(url: url).list() }
        for length in [2, 60, 70, 100] {
            try Self.program().prefix(length).write(to: url)
            #expect(SelfExtractor.kind(of: url) == nil)
        }
    }
}

// MARK: Zstandard and LZ4

/// Set STREAMTOOLS to a folder with the official zstd and lz4 to compare with them.
private let streamTools = ProcessInfo.processInfo.environment["STREAMTOOLS"].map { URL(fileURLWithPath: $0) }

@Suite struct Streams {
    private static func unpack(_ url: URL, limit: Int = 1 << 26) throws -> Data {
        let kind = try #require(StreamKind(of: url))
        let source = try StreamSource(url, kind)
        var data = Data()
        while let piece = source.next() {
            if piece.isEmpty || data.count > limit { return data }
            data.append(contentsOf: piece)
        }
        throw try #require(source.failure)
    }

    @Test(arguments: ["Plain.tar.zst", "Plain.tar.lz4"])
    func tar(name: String) async throws {
        let scratch = try Scratch()
        let archive = Archive(url: testArchives.appendingPathComponent(name))
        let listing = try await archive.list()
        #expect(listing.fileCount == 5 && listing.formatName == "TAR" && listing.editFormat == nil)
        try await archive.test()
        let report = try await archive.extract(listing: listing, to: scratch.url)
        #expect(report.placed.map(\.lastPathComponent) == ["Holiday"])
        #expect(try text(scratch.url.appendingPathComponent("Holiday/notes.txt")).contains("blåbær"))
        #expect(try Data(contentsOf: scratch.url.appendingPathComponent("Holiday/Photos/beach.bin")).count == 150_000)
        // Saving a changed copy would turn it into a plain TAR with the wrong name.
        await #expect(throws: ArchiveError.self) { try await archive.delete(["Holiday/notes.txt"], listing: listing) }
    }

    @Test(arguments: ["notes.txt.zst", "notes.txt.lz4"])
    func singleFile(name: String) async throws {
        let scratch = try Scratch()
        let archive = Archive(url: testArchives.appendingPathComponent(name))
        let listing = try await archive.list()
        #expect(listing.entries.map(\.path) == ["notes.txt"])
        _ = try await archive.extract(listing: listing, to: scratch.url)
        #expect(try text(scratch.url.appendingPathComponent("notes.txt")).contains("blåbær"))
    }

    @Test func xxh32() {
        // From the specification's own test values.
        #expect(XXH32.hash([]) == 0x02CC5D05)
        #expect(XXH32.hash(Array("a".utf8)) == 0x550D7456)
        #expect(XXH32.hash(Array("Nobody inspects the spammish repetition".utf8)) == 0xE2293B2F)
    }

    @Test(arguments: ["Plain.tar.zst", "Plain.tar.lz4", "notes.txt.zst", "notes.txt.lz4"])
    func brokenFiles(name: String) throws {
        let scratch = try Scratch()
        let good = try Data(contentsOf: testArchives.appendingPathComponent(name))
        let original = try Self.unpack(testArchives.appendingPathComponent(name))
        let url = scratch.url.appendingPathComponent(name)
        for length in Set([5, 7, 12, 20, good.count / 2, good.count - 5, good.count - 1]) where length < good.count {
            try good.prefix(length).write(to: url)
            #expect(throws: (any Error).self, "cut to \(length)") { _ = try Self.unpack(url) }
        }
        // A changed byte must be noticed, or not matter. It must never crash or go on for ever.
        var random = SystemRandomNumberGenerator()
        for _ in 0..<(good.count > 1000 ? 25 : 300) {
            var bad = good
            let place = Int.random(in: 4..<good.count, using: &random)
            bad[place] ^= UInt8.random(in: 1...255, using: &random)
            try bad.write(to: url)
            if let result = try? Self.unpack(url) { #expect(result == original, "byte \(place)") }
        }
        try (good + Data("more".utf8)).write(to: url)
        #expect(throws: (any Error).self) { _ = try Self.unpack(url) }
    }

    @Test func nothingElseIsStarted() async throws {
        let scratch = try Scratch()
        // The start of an lzop file, which libarchive would hand to a program called lzop.
        let url = scratch.url.appendingPathComponent("a.tar.gz")
        try (Data([0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(count: 600)).write(to: url)
        do { _ = try await Archive(url: url).list(); Issue.record("opened") } catch {
            #expect(!"\(error)".contains("program"))
        }
    }

    @Test(.enabled(if: streamTools != nil), arguments: [
        ["zstd", "-1"], ["zstd", "-19", "--check"], ["zstd", "--ultra", "-22", "--long=27"], ["zstd", "--fast=5"],
        ["zstd", "--no-check"], ["zstd", "-T4", "-B1MiB"], ["zstd", "--single-thread", "--no-content-size"],
        ["lz4", "-1"], ["lz4", "-9"], ["lz4", "-12", "-BD"], ["lz4", "-B4", "-BD", "-BX"], ["lz4", "-B5", "-BI"],
        ["lz4", "-B7", "--content-size"], ["lz4", "--no-frame-crc"], ["lz4", "-l"], ["lz4", "--fast=9"],
    ])
    func official(command: [String]) throws {
        let scratch = try Scratch()
        var random = SystemRandomNumberGenerator()
        let words = (0..<600).map { _ in String(UInt32.random(in: 0...99_999, using: &random), radix: 36) }
        var mixed = Data()
        while mixed.count < 9_000_000 {
            mixed.append(Data((0..<400).map { _ in words.randomElement(using: &random)! }.joined(separator: " ").utf8))
            if mixed.count % 7 == 0 { mixed.append(Data((0..<9_000).map { _ in UInt8.random(in: 0...255, using: &random) })) }
            if mixed.count % 11 == 0 { mixed.append(Data(repeating: 65, count: 80_000)) }
        }
        let samples = [Data(), Data("x".utf8), Data(repeating: 0, count: 300_000), Data(mixed.prefix(65_536)), mixed]
        var joined = Data(), all = Data()
        for (index, sample) in samples.enumerated() {
            let plain = scratch.url.appendingPathComponent("\(index)"), packed = scratch.url.appendingPathComponent("\(index).packed")
            try sample.write(to: plain)
            let process = Process()
            process.executableURL = streamTools!.appendingPathComponent(command[0])
            process.arguments = Array(command.dropFirst()) + ["-q", "-f", plain.path] + (command[0] == "zstd" ? ["-o"] : []) + [packed.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            #expect(try Self.unpack(packed) == sample, "\(command) sample \(index)")
            joined += try Data(contentsOf: packed) + Data([0x53, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 1, 2, 3]) // a part to skip
            all += sample
        }
        let url = scratch.url.appendingPathComponent("joined")
        try joined.write(to: url)
        #expect(try Self.unpack(url) == all, "\(command) joined")
    }
}
