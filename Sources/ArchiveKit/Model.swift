// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct ArchiveEntry: Hashable, Sendable {
    public enum Kind: Sendable { case file, folder, symlink }

    public var path: String
    public var kind: Kind
    public var size: Int64?
    public var packedSize: Int64?
    public var modified: Date?
    public var isEncrypted: Bool
    public var checksum: String?

    public init(path: String, kind: Kind, size: Int64? = nil, packedSize: Int64? = nil,
                modified: Date? = nil, isEncrypted: Bool = false, checksum: String? = nil) {
        self.path = path
        self.kind = kind
        self.size = size
        self.packedSize = packedSize
        self.modified = modified
        self.isEncrypted = isEncrypted
        self.checksum = checksum
    }

    public var name: String { (path as NSString).lastPathComponent }
}

public struct ArchiveListing: Sendable {
    public var entries: [ArchiveEntry]
    public var formatName: String
    /// Notes such as "solid" or "locked".
    public var traits: [String]
    public var comment: String?
    /// The format this archive can be saved back as, or nil if it is read-only.
    public var editFormat: ArchiveFormat?
    /// The size of the archive file, or of all the parts together if it's split.
    public var sizeOnDisk: Int64 = 0

    public var isEncrypted: Bool { entries.contains(where: \.isEncrypted) }
    public var totalSize: Int64 { entries.reduce(0) { $0 + ($1.size ?? 0) } }
    public var fileCount: Int { entries.lazy.filter { $0.kind != .folder }.count }
}

/// Formats MacRAR can create.
public enum ArchiveFormat: String, CaseIterable, Identifiable, Sendable {
    case zip, rar, sevenZip, tarGzip, tarXz, tarBzip2, tar, torrentZip, torrent7z

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .zip: "ZIP"
        case .rar: "RAR"
        case .sevenZip: "7z"
        case .tarGzip: "TAR + gzip"
        case .tarXz: "TAR + xz"
        case .tarBzip2: "TAR + bzip2"
        case .tar: "TAR"
        case .torrentZip: "TorrentZip"
        case .torrent7z: "Torrent7z"
        }
    }

    public var fileExtension: String {
        switch self {
        case .zip, .torrentZip: "zip"
        case .rar: "rar"
        case .sevenZip, .torrent7z: "7z"
        case .tarGzip: "tar.gz"
        case .tarXz: "tar.xz"
        case .tarBzip2: "tar.bz2"
        case .tar: "tar"
        }
    }

    public var supportsPassword: Bool { self == .zip || self == .rar || self == .sevenZip }
    /// Whether file names can be encrypted too.
    public var canHideNames: Bool { self == .rar || self == .sevenZip }
    public var canSplit: Bool { self == .rar || self == .sevenZip }
    public var supportsLevel: Bool { self != .tar && !isExact }
    /// Whether the same files always give the same archive, byte for byte. That leaves nothing to choose, and no
    /// room for dates, permissions and links.
    public var isExact: Bool { self == .torrentZip || self == .torrent7z }
    /// What to know before choosing it, or nil if there's nothing special.
    public var note: String? {
        isExact ? "The same files always give exactly the same archive. Dates and permissions aren’t kept, and links can’t be stored." : nil
    }
}

public enum CompressionLevel: Int, CaseIterable, Identifiable, Sendable {
    case store, fast, normal, best
    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .store: "None (fastest)"
        case .fast: "Fast"
        case .normal: "Normal"
        case .best: "Best (slowest)"
        }
    }
}

public struct CreateRequest: Sendable {
    public var sources: [URL]
    public var destination: URL
    public var format: ArchiveFormat
    public var level: CompressionLevel = .normal
    public var password: String?
    // RAR and 7z only
    public var hidesNames = false
    public var volumeMegabytes: Int?
    // RAR only
    public var isSolid = false
    public var recoveryPercent: Int?

    public init(sources: [URL], destination: URL, format: ArchiveFormat) {
        self.sources = sources
        self.destination = destination
        self.format = format
    }
}

public struct ExtractReport: Sendable {
    /// Items now in the destination folder.
    public var placed: [URL] = []
    /// Entries left out because they pointed outside the destination folder.
    public var skippedUnsafe: [String] = []
    /// Files already in the destination that were left as they were.
    public var skippedExisting: [URL] = []
}

public enum ArchiveError: LocalizedError, Equatable {
    case passwordRequired
    case wrongPassword
    case rarMissing
    case rarBlocked(path: String)
    case locked
    case damaged(String)
    case partMissing(String)
    /// The file is there, but macOS won't let MacRAR read it.
    case notAllowed(String)
    case unsupported(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .passwordRequired: "This archive needs a password."
        case .wrongPassword: "That password doesn’t open this archive."
        case .rarMissing: "The rar utility is not installed."
        case .rarBlocked: "macOS hasn’t approved the rar utility yet."
        case .locked: "This archive is locked, so it can’t be changed."
        case .damaged(let detail): "The archive is damaged. \(detail)"
        case .partMissing(let name): "A part of this archive is missing: \(name)."
        case .notAllowed(let name): "MacRAR isn’t allowed to read “\(name)”."
        case .unsupported(let detail): detail
        case .failed(let detail): detail
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .rarMissing:
            "MacRAR opens RAR archives by itself, but needs it to create, change and repair them."
        case .rarBlocked(let path):
            "MacRAR needs it to create, change and repair RAR archives. If you trust \(path), allow it in System Settings › Privacy & Security, then try again."
        case .notAllowed:
            "Look at Sharing & Permissions in the file’s Info window in Finder, and at Files & Folders in System Settings › Privacy & Security."
        case .partMissing: "Put all the parts in the same folder and try again."
        default: nil
        }
    }
}

/// Reports a fraction from 0 to 1. May be called from any thread.
public typealias ProgressHandler = @Sendable (Double) -> Void
