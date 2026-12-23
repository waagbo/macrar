// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Common
import Foundation
import os
import SevenZip

/// Everything MacRAR does with 7z archives, using the engine from the 7-Zip source.
enum SevenZipBackend {
    static func isSevenZip(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let signature = SelfExtractor.Kind.sevenZip.signature
        return (try? file.read(upToCount: signature.count)) == signature || SelfExtractor.kind(of: url) == .sevenZip
    }

    static func isSplit(_ url: URL) -> Bool { ArchiveName.isSplitSevenZip(url.lastPathComponent) }

    /// The parts of a split archive in order, or just `url`.
    static func volumes(of url: URL) -> [URL] {
        guard isSplit(url) else { return [url] }
        let width = url.pathExtension.count
        let stem = url.deletingPathExtension()
        var parts: [URL] = []
        while true {
            let number = String(parts.count + 1)
            let part = stem.appendingPathExtension(String(repeating: "0", count: max(0, width - number.count)) + number)
            guard FileManager.default.fileExists(atPath: part.path) else { return parts.isEmpty ? [url] : parts }
            parts.append(part)
        }
    }

    // MARK: Reading

    static func list(_ url: URL, password: String?) async throws -> ArchiveListing {
        try await background { _ in
            let archive = try Opened(url, password: password)
            var traits: [String] = []
            if sz_is_solid(archive.handle) { traits.append("solid") }
            if sz_hides_names(archive.handle) { traits.append("encrypted headers") }
            if isSplit(url) { traits.append("volume") }
            let isProgram = SelfExtractor.kind(of: url) != nil
            if isProgram { traits.append("SFX") }
            let entries = try archive.entries().compactMap { entry -> ArchiveEntry? in
                guard !entry.path.isEmpty, !entry.path.hasPrefix("__MACOSX/") else { return nil }
                let info = entry.info
                let isFile = !info.isFolder
                return ArchiveEntry(
                    path: entry.path, kind: info.isFolder ? .folder : entry.mode.isSymlink ? .symlink : .file,
                    size: isFile ? Int64(clamping: info.size) : nil,
                    packedSize: isFile && (info.packedSize > 0 || info.size == 0) ? Int64(clamping: info.packedSize) : nil,
                    modified: info.hasModified ? Date(timeIntervalSince1970: TimeInterval(info.modified)) : nil,
                    isEncrypted: info.isEncrypted,
                    checksum: info.hasChecksum ? String(format: "%08X", info.checksum) : nil)
            }
            let isEditable = sz_can_change(archive.handle) && !isSplit(url) && !isProgram
            let mark = isEditable ? Torrent7zBackend.mark(of: url) : .none
            if mark == .changed { traits.append("changed since Torrent7z") }
            let format = mark == .intact ? ArchiveFormat.torrent7z : .sevenZip
            return ArchiveListing(entries: entries, formatName: format.title, traits: traits, comment: nil,
                                  editFormat: isEditable ? format : nil)
        }
    }

    static func test(_ url: URL, password: String?, progress: @escaping ProgressHandler) async throws {
        try await background { stop in
            let archive = try Opened(url, password: password)
            try archive.read(nil, into: nil, stop: stop, progress: progress)
        }
    }

    /// Extracts into `root`, an empty folder nothing else is using.
    /// Returns the paths left out because they pointed outside it.
    static func extract(_ url: URL, password: String?, only wanted: Set<String>?, into root: URL,
                        progress: @escaping ProgressHandler) async throws -> [String] {
        try await background { stop in
            let archive = try Opened(url, password: password)
            let output = ExtractionRoot(root, only: wanted)
            let chosen = wanted == nil ? nil : try archive.entries().filter { output.accept($0.raw) != nil }.map(\.index)
            try archive.read(chosen, into: output, stop: stop, progress: progress)
            try output.finish()
            return output.skipped
        }
    }

    // MARK: Writing

    static func create(_ request: CreateRequest, at output: URL, progress: @escaping ProgressHandler) async throws {
        try await background { stop in
            let items = try DiskItem.scan(request.sources, under: "")
            var options = SZOptions(level: [0, 1, 5, 9][request.level.rawValue], password: nil, hidesNames: request.hidesNames)
            try write(items, keeping: [], of: nil, to: output, password: request.password, options: &options,
                      stop: stop, progress: progress)
            if let size = request.volumeMegabytes { try split(output, every: Int64(size) << 20) }
        }
    }

    /// Writes a changed copy of `url` to `output`. Files that stay aren't packed again unless
    /// they share a block with one that goes.
    static func rewrite(_ url: URL, to output: URL, password: String?, removing: Set<String>, adding sources: [URL],
                        under prefix: String, progress: @escaping ProgressHandler) async throws {
        try await background { stop in
            let added = try DiskItem.scan(sources, under: prefix)
            let replaced = removing.union(added.map(\.path))
            let old = try Opened(url, password: password)
            let entries = try old.entries()
            // New files would silently get a different password from the old ones if this one were wrong.
            if password != nil, let sample = entries.filter(\.startsBlock).min(by: { $0.info.size < $1.info.size }) {
                try old.read([sample.index], into: nil, stop: stop, progress: { _ in })
            }
            let kept = entries.filter { !replaced.contains($0.path) }.map(\.index)
            var options = SZOptions(level: 5, password: nil, hidesNames: sz_hides_names(old.handle))
            try write(added, keeping: kept, of: old, to: output, password: password, options: &options,
                      stop: stop, progress: progress)
        }
    }

    private static func write(_ items: [DiskItem], keeping kept: [UInt32], of old: Opened?, to output: URL,
                              password: String?, options: inout SZOptions, stop: StopFlag,
                              progress: @escaping ProgressHandler) throws {
        let strings = CStrings()
        var list = kept.map { SZItem(keep: Int64($0), path: nil, source: nil, link: nil, size: 0, modified: 0, mode: 0) }
        list += items.map {
            SZItem(keep: -1, path: strings.add($0.path), source: $0.mode.isRegular ? strings.add($0.url.path) : nil,
                   link: $0.symlink.map(strings.add), size: UInt64($0.size), modified: Int64($0.modified), mode: UInt32($0.mode))
        }
        options.password = password.map { UnsafePointer(strings.add($0)) }
        let session = Session(output: nil, entries: [], stop: stop, progress: progress)
        let status = session.withCallbacks { sz_write(old?.handle, output.path, list, UInt32(list.count), &options, $0) }
        try session.check(status, name: output.lastPathComponent)
    }

    /// Cuts a finished archive into "name.7z.001" and so on. Works from the end and shortens the
    /// original as it goes, so it needs little extra room on the disk.
    static func split(_ url: URL, every size: Int64) throws {
        let source = try FileHandle(forUpdating: url)
        defer { try? source.close() }
        let total = Int64(try source.seekToEnd())
        let count = max(1, (total + size - 1) / size)
        let width = max(3, String(count).count)
        func part(_ number: Int64) -> URL {
            let digits = String(number)
            return url.appendingPathExtension(String(repeating: "0", count: width - digits.count) + digits)
        }
        for number in stride(from: count, to: 1, by: -1) {
            let start = (number - 1) * size
            guard FileManager.default.createFile(atPath: part(number).path, contents: nil) else {
                throw ExtractionRoot.writeError(part(number).lastPathComponent)
            }
            let target = try FileHandle(forWritingTo: part(number))
            defer { try? target.close() }
            try source.seek(toOffset: UInt64(start))
            // What FileHandle reads is only freed when a pool ends.
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                guard let data = try source.read(upToCount: 1 << 20), !data.isEmpty else { return false }
                try target.write(contentsOf: data)
                return true
            }) {}
            try source.truncate(atOffset: UInt64(start))
        }
        try FileManager.default.moveItem(at: url, to: part(1))
    }
}

/// Set from the task that asked for the work, read by 7-Zip's threads.
final class StopFlag: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

/// Runs blocking work off the main thread. 7-Zip reports progress on threads of its own, where
/// `Task.isCancelled` doesn't work, so cancelling also sets a flag.
func background<T: Sendable>(_ work: @escaping @Sendable (StopFlag) throws -> T) async throws -> T {
    let stop = StopFlag()
    let task = Task.detached(priority: .userInitiated) { try work(stop) }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { stop.set(); task.cancel() }
}

/// Keeps C copies of strings alive for one call.
final class CStrings {
    private var all: [UnsafeMutablePointer<CChar>] = []
    func add(_ text: String) -> UnsafePointer<CChar> {
        let copy = strdup(text)!
        all.append(copy)
        return UnsafePointer(copy)
    }
    deinit {
        for text in all {
            memset_s(text, strlen(text), 0, strlen(text)) // one of them may be a password
            free(text)
        }
    }
}

private struct Entry {
    var index: UInt32
    var raw: String
    /// `raw` without empty and "." parts, as shown in listings.
    var path: String
    var info: SZEntry
    /// Whether this is the first encrypted file in its block, so nothing has to be unpacked to reach it.
    var startsBlock: Bool

    /// The Unix mode, or 0 if the archive was made on Windows.
    var mode: mode_t { info.hasAttributes && info.attributes & 0x8000 != 0 ? mode_t(info.attributes >> 16) : 0 }
}

/// An open archive.
private final class Opened {
    let handle: OpaquePointer
    private let url: URL

    init(_ url: URL, password: String?) throws {
        self.url = url
        let volumes = SevenZipBackend.volumes(of: url)
        let strings = CStrings()
        let paths: [UnsafePointer<CChar>?] = volumes.map { strings.add($0.path) }
        var result: OpaquePointer?
        let status = sz_open(paths, paths.count, password.map(strings.add), &result)
        guard status == SZ_SUCCESS, let result else {
            // A split set that stops early has lost its last parts.
            if status == SZ_CUT_SHORT, SevenZipBackend.isSplit(url) {
                let next = String(volumes.count + 1)
                let width = max(url.pathExtension.count, next.count)
                throw ArchiveError.partMissing(url.deletingPathExtension().lastPathComponent + "."
                    + String(repeating: "0", count: width - next.count) + next)
            }
            throw ArchiveError(sevenZip: status, name: url.lastPathComponent)
        }
        handle = result
    }

    deinit { sz_close(handle) }

    func entries() throws -> [Entry] {
        var found: [Entry] = []
        var blocks: Set<UInt32> = []
        for index in 0..<sz_count(handle) {
            var info = SZEntry()
            guard sz_entry(handle, index, &info), let name = info.path else {
                throw ArchiveError.damaged("The file list can’t be read.")
            }
            let raw = String(cString: name)
            info.path = nil // only valid until the next call
            let isFirst = info.isEncrypted && info.hasBlock && blocks.insert(info.block).inserted
            found.append(Entry(index: index, raw: raw,
                               path: raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/"),
                               info: info, startsBlock: isFirst))
        }
        return found
    }

    /// Unpacks entries, all of them if `indices` is nil. Without `output` it only tests them.
    func read(_ indices: [UInt32]?, into output: ExtractionRoot?, stop: StopFlag, progress: @escaping ProgressHandler) throws {
        if let indices, indices.isEmpty { return }
        let entries = output == nil ? [] : try entries()
        let session = Session(output: output, entries: entries, stop: stop, progress: progress)
        var failed: Int64 = -1
        let status = session.withCallbacks { calls in
            sz_extract(handle, indices, UInt32(indices?.count ?? 0), output == nil, calls, &failed)
        }
        var name = url.lastPathComponent
        var info = SZEntry()
        if failed >= 0, sz_entry(handle, UInt32(failed), &info), let path = info.path { name = String(cString: path) }
        try session.check(status, name: name)
    }
}

/// The Swift end of the callbacks for one call into the engine.
private final class Session {
    private let output: ExtractionRoot?
    private let entries: [Entry]
    private let stop: StopFlag
    private let progress: ProgressHandler
    private var current: (path: String, descriptor: Int32)?
    private var error: Error?

    init(output: ExtractionRoot?, entries: [Entry], stop: StopFlag, progress: @escaping ProgressHandler) {
        self.output = output
        self.entries = entries
        self.stop = stop
        self.progress = progress
    }

    deinit { if let current, current.descriptor >= 0 { close(current.descriptor) } }

    func withCallbacks(_ body: (UnsafePointer<SZCallbacks>) -> SZStatus) -> SZStatus {
        var calls = SZCallbacks(
            context: Unmanaged.passUnretained(self).toOpaque(),
            open: { Unmanaged<Session>.fromOpaque($0!).takeUnretainedValue().open($1) },
            finish: { Unmanaged<Session>.fromOpaque($0!).takeUnretainedValue().finish($1, $2, $3) },
            progress: { Unmanaged<Session>.fromOpaque($0!).takeUnretainedValue().report($1, $2) })
        return withExtendedLifetime(self) { body(&calls) }
    }

    func check(_ status: SZStatus, name: String) throws {
        let code = errno
        if let error { throw error }
        if stop.isSet { throw CancellationError() }
        guard status != SZ_SUCCESS else { return }
        if status == SZ_DISK_ERROR {
            throw ArchiveError.failed("“\(name)” couldn’t be read or written: \(String(cString: strerror(code))).")
        }
        throw ArchiveError(sevenZip: status, name: name)
    }

    private func report(_ done: UInt64, _ total: UInt64) -> Bool {
        if total > 0 { progress(min(1, Double(done) / Double(total))) }
        return !stop.isSet
    }

    private func open(_ index: UInt32) -> Int32 {
        guard let output else { return Int32(SZ_SKIP) }
        let entry = entries[Int(index)]
        do {
            guard let path = output.accept(entry.raw) else { return Int32(SZ_SKIP) }
            let modified = entry.info.hasModified ? time_t(entry.info.modified) : nil
            if entry.info.isFolder {
                try output.addFolder(path, permissions: entry.mode & 0o777, modified: modified)
                return Int32(SZ_SKIP)
            }
            if entry.mode.isSymlink {
                // The file's contents are where the link points. Nothing sane is longer than a path.
                guard entry.info.size <= UInt64(PATH_MAX) else { output.skip(entry.raw); return Int32(SZ_SKIP) }
                current = (path, -1)
                return Int32(SZ_CAPTURE)
            }
            let descriptor = try output.openFile(path)
            current = (path, descriptor)
            return descriptor
        } catch {
            self.error = error
            return Int32(SZ_STOP)
        }
    }

    private func finish(_ index: UInt32, _ data: UnsafeRawPointer?, _ size: Int) -> Bool {
        guard let output, let current else { return true }
        self.current = nil
        let entry = entries[Int(index)]
        if current.descriptor < 0 {
            let target = data.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: size), as: UTF8.self) } ?? ""
            output.addLink(current.path, to: target)
        } else {
            output.closeFile(current.descriptor, current.path, permissions: entry.mode & 0o777,
                             modified: entry.info.hasModified ? time_t(entry.info.modified) : nil)
        }
        return true
    }
}

private extension ArchiveError {
    init(sevenZip status: SZStatus, name: String) {
        switch status {
        case SZ_NOT_ARCHIVE: self = .unsupported("“\(name)” isn’t an archive MacRAR can read.")
        case SZ_PASSWORD_REQUIRED: self = .passwordRequired
        case SZ_WRONG_PASSWORD: self = .wrongPassword
        case SZ_CUT_SHORT: self = .damaged("The end of it is missing.")
        case SZ_DAMAGED: self = .damaged("“\(name)” doesn’t match its checksum.")
        case SZ_UNSUPPORTED: self = .unsupported("“\(name)” uses a compression method MacRAR doesn’t have.")
        case SZ_NO_MEMORY: self = .failed("There isn’t enough memory to open this archive.")
        default: self = .failed("The 7z engine reported a problem with “\(name)”.")
        }
    }
}
