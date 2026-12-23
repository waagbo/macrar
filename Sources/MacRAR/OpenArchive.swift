// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Observation

/// An archive the browser has stepped into.
@MainActor @Observable
final class OpenArchive {
    enum State { case loading, ready(ArchiveListing), locked(wasWrong: Bool), failed(ArchiveError) }

    private(set) var state = State.loading
    private(set) var archive: Archive
    /// What each folder in the archive contains. "" is the top level.
    private(set) var children: [String: [FileItem]] = [:]

    init(url: URL) { archive = Archive(url: url) }

    var url: URL { archive.url }
    var listing: ArchiveListing? { if case .ready(let listing) = state { listing } else { nil } }

    func load(then finish: @escaping @MainActor () -> Void = {}) {
        Task {
            do {
                let listing = try await archive.list()
                children = Self.index(listing.entries)
                state = .ready(listing)
            } catch {
                switch ArchiveError(error) {
                case .passwordRequired: archive.password = nil; state = .locked(wasWrong: false)
                case .wrongPassword: archive.password = nil; state = .locked(wasWrong: true)
                case let other: state = .failed(other)
                }
            }
            finish()
        }
    }

    func reload() {
        state = .loading
        load()
    }

    func unlock(with password: String, then finish: @escaping @MainActor () -> Void) {
        archive.password = password
        state = .loading
        load(then: finish)
    }

    func remember(_ password: String?) { if let password { archive.password = password } }

    /// Groups entries by folder, and adds folders the archive only implies through paths.
    private static func index(_ entries: [ArchiveEntry]) -> [String: [FileItem]] {
        var folders: [String: ArchiveEntry] = [:]
        var files: [ArchiveEntry] = []
        func note(_ path: String) {
            guard !path.isEmpty, path != "/", folders[path] == nil else { return }
            folders[path] = ArchiveEntry(path: path, kind: .folder)
            note((path as NSString).deletingLastPathComponent)
        }
        for entry in entries {
            note((entry.path as NSString).deletingLastPathComponent)
            if entry.kind == .folder { folders[entry.path] = entry } else { files.append(entry) }
        }
        var sizes: [String: (size: Int64, packed: Int64)] = [:]
        for file in files {
            var parent = (file.path as NSString).deletingLastPathComponent
            while !parent.isEmpty, parent != "/" {
                sizes[parent, default: (0, 0)].size += file.size ?? 0
                sizes[parent, default: (0, 0)].packed += file.packedSize ?? 0
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        var result: [String: [FileItem]] = [:]
        for entry in files + folders.values {
            var item = FileItem(entry: entry)
            if item.isFolder, let total = sizes[entry.path] {
                item.size = total.size
                item.packed = total.packed > 0 ? total.packed : nil
            }
            result[(entry.path as NSString).deletingLastPathComponent, default: []].append(item)
        }
        return result
    }
}

extension ArchiveError {
    init(_ error: Error) { self = error as? ArchiveError ?? .failed(error.localizedDescription) }
}

func countText(_ n: Int, _ noun: String = "item") -> String { n == 1 ? "1 \(noun)" : "\(n.formatted()) \(noun)s" }

func byteText(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

/// Previews live here. Old ones are cleared at the next launch rather than when a window
/// closes, because another app may still have the file open.
enum TemporaryFolder {
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacRAR Previews")

    static func make() throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func removeOld() {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created.timeIntervalSinceNow < -86_400 { try? files.removeItem(at: folder) }
        }
    }
}
