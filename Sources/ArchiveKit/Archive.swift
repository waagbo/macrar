// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Common
import Foundation

/// A private work folder that is removed when the work is done.
struct Staging {
    let url: URL

    /// Pass the destination folder to stay on its disk, so finished files move instantly.
    init(near folder: URL?) throws {
        let parent = folder ?? FileManager.default.temporaryDirectory
        url = parent.appendingPathComponent(".MacRAR-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw ArchiveError.failed("MacRAR can’t write to “\(parent.lastPathComponent)”.")
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// One archive on disk. Every operation leaves existing files alone until its result is complete.
public struct Archive: Sendable {
    public let url: URL
    public var password: String?
    private enum Engine { case unrar, sevenZip, libarchive }
    /// What reads this archive.
    private func engine() throws -> Engine {
        try Self.checkAccess(to: url)
        if UnRARBackend.isRar(url) { return .unrar }
        guard SevenZipBackend.isSevenZip(url) else { return .libarchive }
        try SevenZipBackend.volumes(of: url).forEach(Self.checkAccess)
        return .sevenZip
    }

    /// Throws if MacRAR can't open the file, which the engines would report as damage.
    private static func checkAccess(to file: URL) throws {
        let descriptor = open(file.path, O_RDONLY)
        if descriptor >= 0 { close(descriptor); return }
        if errno == EACCES || errno == EPERM { throw ArchiveError.notAllowed(file.lastPathComponent) }
        throw ArchiveError.failed("“\(file.lastPathComponent)” can’t be opened: \(String(cString: strerror(errno))).")
    }

    /// `url` can be any part of a split archive.
    public init(url: URL, password: String? = nil) {
        self.url = ArchivePath.firstVolume(of: url)
        self.password = password
    }

    /// A quick guess from the name, or from the contents for RAR and self-extracting archives.
    public static func looksLikeArchive(_ url: URL) -> Bool {
        hasArchiveName(url) || UnRARBackend.isRar(url) || SelfExtractor.kind(of: url) != nil
    }

    public static func hasArchiveName(_ url: URL) -> Bool { ArchiveName.isArchive(url.lastPathComponent) }

    /// Drops the later parts of split archives, so each archive is there once.
    public static func distinct(_ urls: [URL]) -> [URL] {
        var seen: Set<URL> = []
        return urls.map { ArchivePath.firstVolume(of: $0) }.filter { seen.insert($0).inserted }
    }

    public func list() async throws -> ArchiveListing {
        var listing = switch try engine() {
        case .unrar: try await UnRARBackend.list(url, password: password)
        case .sevenZip: try await SevenZipBackend.list(url, password: password)
        case .libarchive: try await background { try LibArchiveBackend.list(url, password: password) }
        }
        let files = listing.traits.contains("volume") ? parts() : [url]
        listing.sizeOnDisk = files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return listing
    }

    /// The files that make up a split archive, in no particular order.
    private func parts() -> [URL] {
        let name = url.lastPathComponent, stem = ArchiveName.base(name).lowercased(), first = ArchiveName.firstVolume(name)
        let siblings = try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: [.fileSizeKey])
        let parts = siblings?.filter {
            $0.lastPathComponent.lowercased().hasPrefix(stem)
                && ArchiveName.firstVolume($0.lastPathComponent).caseInsensitiveCompare(first) == .orderedSame
        } ?? []
        return parts.isEmpty ? [url] : parts
    }

    /// Reads everything and checks it against the stored checksums.
    public func test(progress: @escaping ProgressHandler = { _ in }) async throws {
        switch try engine() {
        case .unrar: try await UnRARBackend.test(url, password: password, progress: progress)
        case .sevenZip: try await SevenZipBackend.test(url, password: password, progress: progress)
        case .libarchive: try await background { try LibArchiveBackend.test(url, password: password, progress: progress) }
        }
    }

    /// Extracts to `folder`. Pass `selection` to take only those files or folders.
    /// By default nothing is overwritten: an item whose name is taken gets a number added.
    public func extract(_ selection: [String]? = nil, listing: ArchiveListing, to folder: URL,
                        conflicts: ConflictPolicy = .keepBoth, folderPolicy: FolderPolicy = .whenNeeded,
                        progress: @escaping ProgressHandler = { _ in }) async throws -> ExtractReport {
        let engine = try engine()
        let staging = try Staging(near: folder)
        defer { staging.remove() }
        let wanted = selection.map { Self.expand($0, in: listing) }
        let size = listing.entries.reduce(Int64(0)) {
            wanted?.contains($1.path) ?? true ? $0 + ($1.size ?? 0) : $0
        }
        var report = ExtractReport()
        switch engine {
        case .unrar:
            report.skippedUnsafe = try await UnRARBackend.extract(url, password: password, only: wanted,
                                                                  into: staging.url, progress: progress)
        case .sevenZip:
            report.skippedUnsafe = try await SevenZipBackend.extract(url, password: password, only: wanted,
                                                                     into: staging.url, progress: progress)
        case .libarchive:
            report.skippedUnsafe = try await background {
                try LibArchiveBackend.extract(url, password: password, only: wanted, into: staging.url,
                                              totalSize: size, progress: progress)
            }
        }
        if let mark = Quarantine.value(of: url) { Quarantine.apply(mark, toTree: staging.url) }

        let files = FileManager.default
        if let selection {
            for path in Self.topmost(selection) {
                guard let clean = ArchivePath.sanitize(path) else { continue }
                let item = staging.url.appendingPathComponent(clean)
                guard ArchivePath.exists(item) else { continue }
                try Placement.move(item, into: folder, policy: conflicts, report: &report)
            }
            return report
        }
        let names = try files.contentsOfDirectory(atPath: staging.url.path).sorted()
        // Unless told otherwise, keep loose files together instead of scattering them.
        let wraps = folderPolicy == .always || folderPolicy == .whenNeeded && names.count > 1
        if wraps, !names.isEmpty {
            let wrapper = staging.url.appendingPathComponent(".wrapper-\(UUID().uuidString)")
                .appendingPathComponent(ArchivePath.baseName(of: url))
            try files.createDirectory(at: wrapper, withIntermediateDirectories: true)
            for name in names {
                try files.moveItem(at: staging.url.appendingPathComponent(name), to: wrapper.appendingPathComponent(name))
            }
            try Placement.move(wrapper, into: folder, policy: conflicts, report: &report)
        } else {
            for name in names {
                try Placement.move(staging.url.appendingPathComponent(name), into: folder, policy: conflicts, report: &report)
            }
        }
        return report
    }

    /// Adds files or folders inside `folder`, a path in the archive. Same-named files are replaced.
    public func add(_ sources: [URL], into folder: String = "", listing: ArchiveListing,
                    progress: @escaping ProgressHandler = { _ in }) async throws {
        guard folder.isEmpty || listing.editFormat != .rar else {
            throw ArchiveError.unsupported("RAR files can only be added at the top level of the archive.")
        }
        try await change(listing) { copy, format in
            if format == .rar {
                try FileManager.default.copyItem(at: url, to: copy)
                try await RarBackend.add(sources, to: copy, switches: rarSwitches(listing),
                                         password: password, progress: progress)
            } else if format.isExact {
                try await rebuild(listing, as: format, at: copy, removing: [], adding: sources, under: folder, progress: progress)
            } else if format == .sevenZip {
                try await SevenZipBackend.rewrite(url, to: copy, password: password, removing: [], adding: sources,
                                                  under: folder, progress: progress)
            } else {
                try await background {
                    try LibArchiveBackend.rewrite(url, to: copy, format: format, password: password, removing: [],
                                                  adding: sources, under: folder, totalSize: listing.totalSize,
                                                  progress: progress)
                }
            }
        }
    }

    public func delete(_ selection: [String], listing: ArchiveListing,
                       progress: @escaping ProgressHandler = { _ in }) async throws {
        let doomed = Self.expand(selection, in: listing)
        guard listing.entries.contains(where: { !doomed.contains($0.path) }) else {
            throw ArchiveError.unsupported("That would leave the archive empty. To remove everything, delete the archive in Finder.")
        }
        try await change(listing) { copy, format in
            if format == .rar {
                if let name = doomed.first(where: { $0.contains("*") || $0.contains("?") }) {
                    throw ArchiveError.unsupported("RAR would treat “\(name)” as a wildcard and could delete other files, so MacRAR won’t delete it.")
                }
                try FileManager.default.copyItem(at: url, to: copy)
                try await RarBackend.delete(doomed, from: copy, password: password, progress: progress)
            } else if format.isExact {
                try await rebuild(listing, as: format, at: copy, removing: doomed, adding: [], under: "", progress: progress)
            } else if format == .sevenZip {
                try await SevenZipBackend.rewrite(url, to: copy, password: password, removing: doomed, adding: [],
                                                  under: "", progress: progress)
            } else {
                try await background {
                    try LibArchiveBackend.rewrite(url, to: copy, format: format, password: password, removing: doomed,
                                                  adding: [], under: "", totalSize: listing.totalSize,
                                                  progress: progress)
                }
            }
        }
    }

    /// Makes a changed copy of an archive whose bytes follow from its contents, so everything is packed again.
    private func rebuild(_ listing: ArchiveListing, as format: ArchiveFormat, at output: URL, removing: Set<String>,
                         adding sources: [URL], under folder: String, progress: @escaping ProgressHandler) async throws {
        let added = try DiskItem.scan(sources, under: folder)
        let gone = removing.union(added.map(\.path))
        let staging = try Staging(near: output.deletingLastPathComponent())
        defer { staging.remove() }
        let report = try await extractAll(listing, to: staging.url) { progress($0 / 4) }
        guard report.skippedUnsafe.isEmpty else {
            throw ArchiveError.unsupported("Some items in “\(url.lastPathComponent)” point outside the archive, so changing it would lose them.")
        }
        let kept = listing.entries.filter { !gone.contains($0.path) }.map {
            DiskItem(url: staging.url.appendingPathComponent($0.path), path: $0.path,
                     mode: $0.kind == .folder ? S_IFDIR : S_IFREG, size: $0.size ?? 0, modified: 0)
        }
        try await Self.write(kept + added, as: format, at: output) { progress(0.25 + $0 * 3 / 4) }
    }

    /// Extracts everything to an empty folder, or stops if two names would be one there.
    private func extractAll(_ listing: ArchiveListing, to folder: URL, progress: @escaping ProgressHandler) async throws -> ExtractReport {
        let isSensitive = try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        if isSensitive != true {
            var names: [String: String] = [:]
            for path in listing.entries.lazy.filter({ $0.kind != .folder }).map(\.path) {
                let other = names.updateValue(path, forKey: path.precomposedStringWithCanonicalMapping.lowercased())
                if let other, other != path {
                    throw ArchiveError.unsupported("“\(other)” and “\(path)” only differ in capital letters, and this disk can’t have both.")
                }
            }
        }
        return try await extract(listing: listing, to: folder, folderPolicy: .never, progress: progress)
    }

    private static func write(_ items: [DiskItem], as format: ArchiveFormat, at output: URL, progress: @escaping ProgressHandler) async throws {
        try await background { stop in
            if format == .torrentZip {
                try TorrentZip.create(items, at: output, progress: progress)
            } else {
                try Torrent7zBackend.create(items, at: output, stop: stop, progress: progress)
            }
        }
    }

    private func rarSwitches(_ listing: ArchiveListing) -> [String] {
        var switches = ["-ol", "-x.DS_Store"]
        if password != nil {
            switches.append(listing.traits.contains("encrypted headers") ? "-hp" : "-p")
        }
        return switches
    }

    /// Makes the change on a copy and swaps it in only if everything worked.
    private func change(_ listing: ArchiveListing, _ body: (URL, ArchiveFormat) async throws -> Void) async throws {
        guard let format = listing.editFormat else {
            throw listing.traits.contains("lock") ? ArchiveError.locked
                : .unsupported("MacRAR can read this kind of archive but not change it.")
        }
        if listing.isEncrypted && password == nil { throw ArchiveError.passwordRequired }
        let staging = try Staging(near: url.deletingLastPathComponent())
        defer { staging.remove() }
        let copy = staging.url.appendingPathComponent(url.lastPathComponent)
        try await body(copy, format)
        try Task.checkCancellation()
        _ = try FileManager.default.replaceItemAt(url, withItemAt: copy)
    }

    /// Creates an archive and returns the files made, more than one if it was split.
    @discardableResult
    public static func create(_ request: CreateRequest,
                              progress: @escaping ProgressHandler = { _ in }) async throws -> [URL] {
        guard !request.sources.isEmpty else { throw ArchiveError.failed("Choose something to archive first.") }
        let names = request.sources.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased() }
        guard Set(names).count == names.count else {
            throw ArchiveError.unsupported("Two of the chosen items have the same name. Rename one and try again.")
        }
        let folder = request.destination.deletingLastPathComponent()
        let staging = try Staging(near: folder)
        defer { staging.remove() }

        if request.format == .rar {
            try await RarBackend.create(request, in: staging.url, progress: progress)
        } else {
            let output = staging.url.appendingPathComponent(request.destination.lastPathComponent)
            if request.format.isExact {
                try await write(DiskItem.scan(request.sources, under: ""), as: request.format, at: output, progress: progress)
            } else if request.format == .sevenZip {
                try await SevenZipBackend.create(request, at: output, progress: progress)
            } else {
                try await background { try LibArchiveBackend.create(request, at: output, progress: progress) }
            }
        }
        try Task.checkCancellation()

        let files = FileManager.default
        let made = try files.contentsOfDirectory(at: staging.url, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        if made.count == 1, made[0].lastPathComponent == request.destination.lastPathComponent {
            // The save panel has already asked about replacing this one.
            if files.fileExists(atPath: request.destination.path) {
                _ = try files.replaceItemAt(request.destination, withItemAt: made[0])
            } else {
                try files.moveItem(at: made[0], to: request.destination)
            }
            return [request.destination]
        }
        let targets = made.map { folder.appendingPathComponent($0.lastPathComponent) }
        if let taken = targets.first(where: ArchivePath.exists) {
            throw ArchiveError.failed("“\(taken.lastPathComponent)” already exists. Choose another name.")
        }
        for (part, target) in zip(made, targets) { try files.moveItem(at: part, to: target) }
        return targets
    }

    /// Repacks an archive in another format, next to `request.destination`. The original stays.
    /// `request.sources` is ignored.
    public func convert(_ request: CreateRequest, progress: @escaping ProgressHandler = { _ in }) async throws -> [URL] {
        let listing = try await list()
        let staging = try Staging(near: request.destination.deletingLastPathComponent())
        defer { staging.remove() }
        let report = try await extractAll(listing, to: staging.url) { progress($0 / 2) }
        guard report.skippedUnsafe.isEmpty else {
            throw ArchiveError.unsupported("Some items in “\(url.lastPathComponent)” point outside the archive, so converting it would lose them.")
        }
        var request = request
        request.sources = try FileManager.default.contentsOfDirectory(at: staging.url, includingPropertiesForKeys: nil)
        let made = try await Self.create(request) { progress(0.5 + $0 / 2) }
        if let mark = Quarantine.value(of: url) { made.forEach { Quarantine.apply(mark, toTree: $0) } }
        return made
    }

    // MARK: RAR maintenance

    /// Saves a repaired copy next to the archive and returns it, or nil if nothing was damaged.
    public func repair(progress: @escaping ProgressHandler = { _ in }) async throws -> URL? {
        let folder = url.deletingLastPathComponent()
        let staging = try Staging(near: folder)
        defer { staging.remove() }
        guard let fixed = try await RarBackend.repair(url, password: password, into: staging.url, progress: progress)
        else { return nil }
        if let mark = Quarantine.value(of: url) { Quarantine.apply(mark, toTree: fixed) }
        let target = ArchivePath.unusedURL(for: ArchivePath.baseName(of: url) + " (repaired).rar", in: folder)
        try FileManager.default.moveItem(at: fixed, to: target)
        return target
    }

    /// Locks the archive for good: RAR has no command to unlock one.
    public func lock(listing: ArchiveListing) async throws { try await maintain(["k"], listing) }

    public func addRecoveryData(percent: Int, listing: ArchiveListing) async throws {
        try await maintain(["rr\(percent)p"], listing)
    }

    public func setComment(_ text: String, listing: ArchiveListing) async throws {
        let folder = try Staging(near: nil)
        defer { folder.remove() }
        let file = folder.url.appendingPathComponent("comment.txt")
        try Data(text.utf8).write(to: file)
        try await maintain(["c", "-scfc", "-z" + file.path], listing)
    }

    private func maintain(_ command: [String], _ listing: ArchiveListing) async throws {
        guard listing.formatName.hasPrefix("RAR") else {
            throw ArchiveError.unsupported("Only RAR archives have this feature.")
        }
        try await change(listing) { copy, _ in
            try FileManager.default.copyItem(at: url, to: copy)
            try await RarBackend.maintain(command, on: copy, password: password)
        }
    }

    /// Adds everything inside the chosen folders to the selection.
    static func expand(_ selection: [String], in listing: ArchiveListing) -> Set<String> {
        let chosen = Set(selection)
        return Set(listing.entries.lazy.map(\.path).filter { path in
            if chosen.contains(path) { return true }
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, parent != "/" {
                if chosen.contains(parent) { return true }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return false
        })
    }

    /// Drops items that are inside another chosen folder.
    public static func topmost(_ selection: [String]) -> [String] {
        let chosen = Set(selection)
        return selection.filter { path in
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, parent != "/" {
                if chosen.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }
    }
}

/// Runs blocking work off the main thread and passes cancellation on to it.
func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated) { try work() }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}
