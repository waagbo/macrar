// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct SearchHit: Identifiable, Hashable, Sendable {
    public let id = UUID()
    /// The file itself, or the archive that contains the match.
    public let url: URL
    /// The path inside the archive, or nil for a file on disk.
    public let entryPath: String?
    public let size: Int64?
    public let modified: Date?

    public var name: String { entryPath.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent }
}

public struct SearchSummary: Sendable {
    public var archivesRead = 0
    /// Archives that couldn't be searched, such as ones with encrypted file names.
    public var unreadable: [URL] = []
}

public enum ArchiveSearch {
    /// Plain text matches any part of a name. With * or ? the whole name has to match.
    static func matches(_ name: String, _ query: String) -> Bool {
        guard query.contains("*") || query.contains("?") else { return name.localizedStandardContains(query) }
        return fnmatch(query.lowercased(), name.precomposedStringWithCanonicalMapping.lowercased(), 0) == 0
    }

    public static func run(in folder: URL, query: String, insideArchives: Bool,
                           onHit: @escaping @Sendable (SearchHit) -> Void) async throws -> SearchSummary {
        let query = query.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
        var summary = SearchSummary()
        guard !query.isEmpty else { return summary }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                   options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var searched: Set<URL> = []
        while let url = files?.nextObject() as? URL {
            try Task.checkCancellation()
            let info = try? url.resourceValues(forKeys: keys)
            if matches(url.lastPathComponent, query) {
                onHit(SearchHit(url: url, entryPath: nil, size: info?.fileSize.map(Int64.init),
                                modified: info?.contentModificationDate))
            }
            guard insideArchives, info?.isRegularFile == true, Archive.hasArchiveName(url) else { continue }
            // Any part of a split archive opens the whole set, so only the first one found is read.
            let archive = Archive(url: url)
            guard searched.insert(archive.url).inserted else { continue }
            do {
                let listing = try await archive.list()
                summary.archivesRead += 1
                for entry in listing.entries where matches(entry.name, query) {
                    onHit(SearchHit(url: archive.url, entryPath: entry.path, size: entry.size, modified: entry.modified))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary.unreadable.append(archive.url)
            }
        }
        return summary
    }
}
