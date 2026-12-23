// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later
// with an additional permission under section 7: see UNRAR-EXCEPTION.txt

import Common
import Foundation
import UnRAR

/// Opens RAR archives, using RARLAB's UnRAR source. Creating and changing them is `RarBackend`'s job.
enum UnRARBackend {
    static func isRar(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let signature = SelfExtractor.Kind.rar.signature
        return (try? file.read(upToCount: signature.count)) == signature || SelfExtractor.kind(of: url) == .rar
    }

    static func list(_ url: URL, password: String?) async throws -> ArchiveListing {
        try await background {
            let archive = try OpenRar(url, password: password, listing: true)
            var entries: [ArchiveEntry] = []
            var isRar5 = true
            while let entry = try archive.next() {
                isRar5 = entry.info.isRar5
                try archive.skip()
                let checksum = entry.info.hasChecksum ? String(format: "%08X", entry.info.checksum) : nil
                // The last piece of a file in several parts has the checksum of the whole file.
                if entry.info.isContinuation, let last = entries.last, last.path == entry.path {
                    entries[entries.count - 1].packedSize = (last.packedSize ?? 0) + Int64(clamping: entry.info.packedSize)
                    entries[entries.count - 1].checksum = checksum
                    continue
                }
                guard !entry.path.isEmpty, !entry.path.hasPrefix("__MACOSX/") else { continue }
                let isFolder = entry.info.kind == UR_FOLDER
                entries.append(ArchiveEntry(
                    path: entry.path, kind: isFolder ? .folder : entry.isSymlink ? .symlink : .file,
                    size: isFolder || !entry.info.hasSize ? nil : Int64(clamping: entry.info.size),
                    packedSize: isFolder ? nil : Int64(clamping: entry.info.packedSize),
                    modified: entry.modified.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    isEncrypted: entry.info.isEncrypted, checksum: isFolder ? nil : checksum))
            }
            let isProgram = SelfExtractor.kind(of: url) != nil
            let isVolume = ur_is_volume(archive.handle), isLocked = ur_is_locked(archive.handle)
            let traits = [
                (ur_is_solid(archive.handle), "solid"), (isProgram, "SFX"), (isVolume, "volume"),
                (ur_has_recovery_data(archive.handle), "recovery record"), (isLocked, "lock"),
                (ur_hides_names(archive.handle), "encrypted headers"),
            ]
            return ArchiveListing(entries: entries, formatName: isRar5 ? "RAR 5" : "RAR 4",
                                  traits: traits.filter(\.0).map(\.1), comment: archive.comment,
                                  editFormat: isProgram || isVolume || isLocked ? nil : .rar)
        }
    }

    static func test(_ url: URL, password: String?, progress: @escaping ProgressHandler) async throws {
        try await background { try unpack(url, password: password, into: nil, progress: progress) }
    }

    /// Extracts into `root`, an empty folder nothing else is using.
    /// Returns the paths left out because they pointed outside it.
    static func extract(_ url: URL, password: String?, only wanted: Set<String>?, into root: URL,
                        progress: @escaping ProgressHandler) async throws -> [String] {
        try await background {
            let output = ExtractionRoot(root, only: wanted)
            try unpack(url, password: password, into: output, progress: progress)
            try output.finish()
            return output.skipped
        }
    }

    /// What to do with an entry. UnRAR never writes files itself, so that `ExtractionRoot` can keep
    /// them all inside its folder.
    private enum Step {
        case skip
        case test
        case write(String)
        /// The same as an earlier file, which is at the second path.
        case link(String, to: String)
        case copy(String, of: String)

        /// Where this puts something.
        var path: String? {
            switch self {
            case .skip, .test: nil
            case .write(let path), .link(let path, _), .copy(let path, _): path
            }
        }
    }

    private static func unpack(_ url: URL, password: String?, into output: ExtractionRoot?, progress: @escaping ProgressHandler) throws {
        let entries = try OpenRar(url, password: password, listing: true).all()
        if entries.first?.info.isContinuation == true {
            throw ArchiveError.partMissing(ArchiveName.firstVolume(url.lastPathComponent))
        }
        let whole = entries.filter { !$0.info.isContinuation }
        var steps = try whole.map { entry -> Step in
            try Task.checkCancellation()
            guard let output else { return .test }
            return output.accept(entry.raw).map(Step.write) ?? .skip
        }
        for (index, entry) in whole.enumerated() where entry.repeatsAnother {
            guard case .write(let path) = steps[index] else { continue }
            // Follow it back to a file that is being extracted, or else to the one with the contents.
            var source: Int? = index
            repeat { source = target(of: source!, in: whole) } while source.map { steps[$0].path == nil && whole[$0].repeatsAnother } ?? false
            guard let source, !whole[source].isLinkOrFolder else { output?.skip(entry.raw); steps[index] = .skip; continue }
            // If that one isn't wanted itself, unpack it out of sight.
            let original = steps[source].path ?? ".MacRAR-\(UUID().uuidString)"
            if steps[source].path == nil { steps[source] = .write(original) }
            steps[index] = entry.info.kind == UR_COPY ? .copy(path, of: original) : .link(path, to: original)
        }
        guard let last = steps.lastIndex(where: { if case .skip = $0 { false } else { true } }) else { return }

        let archive = try OpenRar(url, password: password, listing: false)
        let isSolid = ur_is_solid(archive.handle)
        // In a solid archive, everything before a file has to be unpacked to reach it.
        let total = zip(whole, steps).prefix(last + 1).reduce(UInt64(0)) { sum, item in
            if case .skip = item.1, !isSolid { return sum }
            return item.0.info.hasSize ? sum.addingReportingOverflow(item.0.info.size).partialValue : sum
        }
        var done: UInt64 = 0
        let report = { (count: Int) in
            done += UInt64(count)
            if total > 0 { progress(min(1, Double(done) / Double(total))) }
        }

        var index = 0
        while index <= last, let entry = try archive.next() {
            if entry.info.isContinuation { try archive.skip(); continue }
            guard index < whole.count, entry.raw == whole[index].raw else { throw ArchiveError.damaged("Its file list changed while it was read.") }
            defer { index += 1 }
            switch steps[index] {
            case .skip:
                if isSolid { try archive.read(entry, isWanted: false) { report($0.count) } } else { try archive.skip() }
            case .test:
                try archive.read(entry) { report($0.count) }
            case .write(let path):
                try write(entry, to: path, archive, output!, report)
            case .link(let path, let source):
                try archive.skip()
                try output!.addHardLink(path, to: source)
            case .copy(let path, let source):
                try archive.skip()
                try output!.addCopy(path, of: source, permissions: entry.permissions, modified: entry.modified)
                report(Int(clamping: entry.info.size))
            }
        }
        guard index > last else { throw ArchiveError.damaged("The end of it is missing.") }
    }

    /// The earlier entry that a hard link or copy stands for.
    private static func target(of index: Int, in entries: [RarEntry]) -> Int? {
        guard let target = ArchivePath.sanitize(entries[index].target) else { return nil }
        return entries[..<index].lastIndex { ArchivePath.sanitize($0.raw) == target }
    }

    private static func write(_ entry: RarEntry, to path: String, _ archive: OpenRar, _ output: ExtractionRoot,
                              _ report: (Int) -> Void) throws {
        switch entry.info.kind {
        case UR_FOLDER:
            try archive.skip()
            try output.addFolder(path, permissions: entry.permissions, modified: entry.modified)
        case UR_SYMLINK:
            try archive.skip()
            output.addLink(path, to: entry.target)
        case UR_OLD_SYMLINK:
            output.addLink(path, to: try archive.readLink(entry, scratch: output.scratchURL()))
        default:
            let descriptor = try output.openFile(path)
            do {
                try archive.read(entry) { data in
                    try ExtractionRoot.write(data, to: descriptor, path)
                    report(data.count)
                }
            } catch {
                close(descriptor)
                throw error
            }
            output.closeFile(descriptor, path, permissions: entry.permissions, modified: entry.modified)
        }
    }
}

private struct RarEntry {
    /// As stored in the archive.
    var raw: String
    /// `raw` without empty and "." parts, as shown in listings.
    var path: String
    var target: String
    var info: UREntry

    /// Whether it has no contents of its own, but those of an earlier entry.
    var repeatsAnother: Bool { info.kind == UR_HARD_LINK || info.kind == UR_COPY }
    var isLinkOrFolder: Bool { isSymlink || info.kind == UR_FOLDER }
    var isSymlink: Bool { info.kind == UR_SYMLINK || info.kind == UR_OLD_SYMLINK }
    /// 0 if the archive was made on Windows.
    var permissions: mode_t { mode_t(info.mode & 0o777) }
    var modified: time_t? { info.hasModified ? time_t(info.modified) : nil }
}

/// An open archive, for one thread.
private final class OpenRar {
    let handle: OpaquePointer
    private let url: URL
    /// Whether some encrypted file came out right, which proves the password.
    private var passwordWorks = false
    private var isEmpty = true

    init(_ url: URL, password: String?, listing: Bool) throws {
        self.url = url
        var result: OpaquePointer?
        // Newer RARs can ask for as much as 64 GB. Leave half of the memory for everything else.
        let status = ur_open(url.path, password, listing, ProcessInfo.processInfo.physicalMemory / 2, &result)
        guard status == UR_SUCCESS, let result else { throw Self.error(status, url.lastPathComponent, nil, nil) }
        handle = result
    }

    deinit { ur_close(handle) }

    var comment: String? {
        ur_comment(handle).map { String(cString: $0).trimmingCharacters(in: .newlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func next() throws -> RarEntry? {
        try Task.checkCancellation()
        var info = UREntry()
        let status = ur_next(handle, &info)
        if status == UR_END {
            // RAR never makes an archive without files, so the rest of this one got lost.
            guard !isEmpty else { throw Self.error(UR_CUT_SHORT, url.lastPathComponent, nil, nil) }
            return nil
        }
        try check(status, nil)
        isEmpty = false
        let raw = String(cString: info.path)
        defer { (info.path, info.target) = (nil, nil) }
        return RarEntry(raw: raw, path: raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/"),
                        target: String(cString: info.target), info: info)
    }

    func all() throws -> [RarEntry] {
        var entries: [RarEntry] = []
        while let entry = try next() {
            entries.append(entry)
            try skip()
        }
        return entries
    }

    func skip() throws { try check(ur_skip(handle), nil) }

    /// Unpacks an entry and checks it. Pass `isWanted: false` for one that is only in the way: if it's
    /// damaged, that matters only to the files after it, which then don't match their own checksums.
    func read(_ entry: RarEntry, isWanted: Bool = true, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        var failure: Error?
        var size = 0
        let status = withoutActuallyEscaping(body) { body in
            let sink = Sink { data in
                do { size += data.count; try Task.checkCancellation(); try body(data); return true } catch { failure = error; return false }
            }
            return withExtendedLifetime(sink) {
                ur_read(handle, { context, data, size in
                    Unmanaged<Sink>.fromOpaque(context!).takeUnretainedValue().body(UnsafeRawBufferPointer(start: data, count: size))
                }, Unmanaged.passUnretained(sink).toOpaque())
            }
        }
        if let failure { throw failure }
        if status == UR_DAMAGED, !isWanted { return }
        try check(status, entry)
        if entry.info.isEncrypted, size > 0 { passwordWorks = true }
    }

    func readLink(_ entry: RarEntry, scratch: URL) throws -> String {
        var target: UnsafePointer<CChar>?
        try check(ur_read_link(handle, scratch.path, &target), entry)
        return target.map { String(cString: $0) } ?? ""
    }

    private func check(_ status: URStatus, _ entry: RarEntry?) throws {
        guard status != UR_SUCCESS else { return }
        let missing = String(cString: ur_missing_part(handle))
        if status == UR_PART_MISSING, ArchivePath.exists(url.deletingLastPathComponent().appendingPathComponent(missing)) {
            throw ArchiveError.notAllowed(missing)
        }
        // RAR 4 can't tell a wrong password from damage, and a wrong password is far more common.
        if status == UR_DAMAGED, let entry, entry.info.isEncrypted, !entry.info.isRar5, !passwordWorks { throw ArchiveError.wrongPassword }
        throw Self.error(status, entry?.raw ?? url.lastPathComponent, entry, missing)
    }

    private static func error(_ status: URStatus, _ name: String, _ entry: RarEntry?, _ missingPart: String?) -> ArchiveError {
        switch status {
        case UR_NOT_ARCHIVE: .damaged("The beginning of it can’t be read.")
        case UR_PASSWORD_REQUIRED: .passwordRequired
        case UR_WRONG_PASSWORD: .wrongPassword
        case UR_PART_MISSING: .partMissing(missingPart ?? name)
        case UR_CUT_SHORT: .damaged("The end of it is missing.")
        case UR_DAMAGED: .damaged(entry == nil ? "The file list can’t be read." : "“\(name)” doesn’t match its checksum.")
        case UR_UNSUPPORTED: .unsupported("“\(name)” was packed with a newer version of RAR than MacRAR knows.")
        case UR_TOO_LARGE: .unsupported("Unpacking “\(name)” takes \(memory(entry)) of memory, which is too much for this Mac.")
        case UR_DISK_ERROR: .failed("“\(name)” couldn’t be read or written.")
        case UR_NO_MEMORY: .failed("There isn’t enough memory to open this archive.")
        default: .failed("UnRAR reported a problem with “\(name)”.")
        }
    }

    private static func memory(_ entry: RarEntry?) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: entry?.info.dictionary ?? 0), countStyle: .memory)
    }

    /// Carries a closure through C.
    private final class Sink {
        let body: (UnsafeRawBufferPointer) -> Bool
        init(_ body: @escaping (UnsafeRawBufferPointer) -> Bool) { self.body = body }
    }
}
