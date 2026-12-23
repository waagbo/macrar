// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Common
import Foundation

public enum ArchivePath {
    /// Cleans an entry path. Returns nil if it could land outside the folder it is extracted to.
    public static func sanitize(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\0") else { return nil }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts.joined(separator: "/")
    }

    /// Whether a symlink stored at `path` keeps pointing inside the extraction root.
    public static func linkStaysInside(path: String, target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/") else { return false }
        var depth = path.split(separator: "/").count - 1
        for part in target.split(separator: "/") where part != "." {
            depth += part == ".." ? -1 : 1
            if depth < 0 { return false }
        }
        return true
    }

    /// A name in `folder` nothing else uses: "a.txt", then "a 2.txt", "a 3.txt"…
    public static func unusedURL(for name: String, in folder: URL) -> URL {
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let (stem, suffix) = splitName(name)
        var n = 2
        while true {
            let candidate = folder.appendingPathComponent("\(stem) \(n)\(suffix)")
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// Splits off the extension and keeps pairs such as ".tar.gz" together.
    public static func splitName(_ name: String) -> (stem: String, suffix: String) { ArchiveName.split(name) }

    /// The folder name to extract an archive into.
    public static func baseName(of archive: URL) -> String { ArchiveName.base(archive.lastPathComponent) }

    /// Later parts of a split archive can't be opened on their own, so this finds the first.
    /// Returns `url` itself if it isn't a later part or the first one isn't there.
    public static func firstVolume(of url: URL) -> URL {
        let first = url.deletingLastPathComponent().appendingPathComponent(ArchiveName.firstVolume(url.lastPathComponent))
        return FileManager.default.fileExists(atPath: first.path) ? first : url
    }

    /// Whether a RAR is the first of several parts, going by the names.
    static func isSplitRar(_ first: URL) -> Bool {
        first.lastPathComponent.range(of: #"\.(part\d+\.(rar|exe)|[r-z]\d\d)$"#, options: [.regularExpression, .caseInsensitive]) != nil
            || exists(first.deletingPathExtension().appendingPathExtension("r00"))
    }

    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
}

/// Copies the "downloaded from the internet" mark from an archive to what came out of it,
/// so Gatekeeper still checks apps that arrived inside an archive.
enum Quarantine {
    private static let name = "com.apple.quarantine"

    static func value(of url: URL) -> Data? {
        let length = getxattr(url.path, name, nil, 0, 0, 0)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, length, 0, 0) }
        return read == length ? data : nil
    }

    static func apply(_ value: Data, toTree root: URL) {
        set(value, on: root)
        let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let item = items?.nextObject() as? URL { set(value, on: item) }
    }

    private static func set(_ value: Data, on url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        // A read-only file refuses extended attributes, so make it writable for a moment.
        let isReadOnly = info.st_mode & S_IFMT == S_IFREG && info.st_mode & S_IWUSR == 0
        if isReadOnly { chmod(url.path, (info.st_mode & 0o777) | S_IWUSR) }
        _ = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
        if isReadOnly { chmod(url.path, info.st_mode & 0o777) }
    }
}
