// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import UniformTypeIdentifiers

/// One row in the list: a file on disk, or an entry in an archive.
struct FileItem: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable { case disk(URL), entry(String), parent }

    let source: Source
    let name: String
    let isFolder: Bool
    var isArchive = false
    var isLink = false
    var isEncrypted = false
    var size: Int64?
    var packed: Int64?
    var modified: Date?
    var kind = ""
    var checksum: String?

    var id: String {
        switch source {
        case .disk(let url): url.path
        case .entry(let path): path
        case .parent: ".."
        }
    }
    var url: URL? { if case .disk(let url) = source { url } else { nil } }
    var entryPath: String? { if case .entry(let path) = source { path } else { nil } }

    static let parent = FileItem(source: .parent, name: "..", isFolder: true, kind: "Enclosing folder")

    init(source: Source, name: String, isFolder: Bool, kind: String = "") {
        self.source = source
        self.name = name
        self.isFolder = isFolder
        self.kind = kind
    }

    init(entry: ArchiveEntry) {
        self.init(source: .entry(entry.path), name: entry.name, isFolder: entry.kind == .folder)
        isLink = entry.kind == .symlink
        isEncrypted = entry.isEncrypted
        size = isLink ? nil : entry.size
        packed = entry.packedSize
        modified = entry.modified
        checksum = entry.checksum
        kind = isFolder ? "Folder" : isLink ? "Link" : type.localizedDescription ?? "File"
    }

    /// `found` may spell the folder's path differently, for example /private/tmp for /tmp, so the
    /// row's own path is built from the folder being shown.
    init(disk found: URL, in folder: URL) {
        let info = try? found.resourceValues(forKeys: Self.keys)
        let url = folder.appendingPathComponent(found.lastPathComponent)
        self.init(source: .disk(url), name: url.lastPathComponent,
                  isFolder: info?.isDirectory == true && info?.isPackage != true,
                  kind: info?.localizedTypeDescription ?? "")
        isArchive = info?.isDirectory != true && Archive.hasArchiveName(url)
        size = info?.isDirectory == true ? nil : info?.fileSize.map(Int64.init)
        modified = info?.contentModificationDate
    }

    static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey,
                                            .localizedTypeDescriptionKey]

    var type: UTType { isFolder ? .folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }

    @MainActor var icon: NSImage {
        if let url { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSWorkspace.shared.icon(for: type)
    }

    enum Column: String, CaseIterable {
        case name, size, packed, kind, modified, checksum
        var title: String {
            switch self {
            case .name: "Name"
            case .size: "Size"
            case .packed: "Packed"
            case .kind: "Type"
            case .modified: "Modified"
            case .checksum: "CRC-32"
            }
        }
    }

    /// Folders first, then by the chosen column, then by name.
    static func sort(_ items: [FileItem], by column: Column, ascending: Bool) -> [FileItem] {
        func order<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
            a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        }
        return items.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let byName = a.name.localizedStandardCompare(b.name)
            let result: ComparisonResult = switch column {
            case .name: byName
            case .size: order(a.size ?? -1, b.size ?? -1)
            case .packed: order(a.packed ?? -1, b.packed ?? -1)
            case .kind: a.kind.localizedStandardCompare(b.kind)
            case .modified: order(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .checksum: order(a.checksum ?? "", b.checksum ?? "")
            }
            if result == .orderedSame { return byName == .orderedAscending }
            return result == (ascending ? .orderedAscending : .orderedDescending)
        }
    }
}
