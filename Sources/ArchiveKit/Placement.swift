// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What to do when an extracted item's name is already taken.
public enum ConflictPolicy: String, CaseIterable, Identifiable, Sendable {
    case keepBoth, skip, replace
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .keepBoth: "Keep both"
        case .skip: "Keep the existing file"
        case .replace: "Replace the existing file"
        }
    }
}

/// Whether to put everything in a folder named after the archive.
public enum FolderPolicy: String, CaseIterable, Identifiable, Sendable {
    case whenNeeded, always, never
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .whenNeeded: "When there are loose files"
        case .always: "Always"
        case .never: "Never"
        }
    }
}

enum Placement {
    private static func isRealFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode.isFolder
    }

    /// Moves `item` into `folder`. Folders that exist on both sides are merged, unless both are
    /// kept. A folder is never replaced by a file, or a file by a folder.
    static func move(_ item: URL, into folder: URL, policy: ConflictPolicy, report: inout ExtractReport,
                     isTop: Bool = true) throws {
        var target = folder.appendingPathComponent(item.lastPathComponent)
        if ArchivePath.exists(target) {
            let folders = (isRealFolder(item), isRealFolder(target))
            if policy != .keepBoth, folders == (true, true) {
                for name in try FileManager.default.contentsOfDirectory(atPath: item.path).sorted() {
                    try move(item.appendingPathComponent(name), into: target, policy: policy, report: &report, isTop: false)
                }
                if isTop { report.placed.append(target) }
                return
            }
            if policy == .skip {
                report.skippedExisting.append(target)
                return
            }
            if policy == .replace, folders == (false, false) {
                // rename() swaps the file in one step, so the old one is never half gone.
                guard rename(item.path, target.path) == 0 else {
                    throw ArchiveError.failed("Couldn’t replace “\(target.lastPathComponent)”: \(String(cString: strerror(errno))).")
                }
                if isTop { report.placed.append(target) }
                return
            }
            target = ArchivePath.unusedURL(for: item.lastPathComponent, in: folder)
        }
        try FileManager.default.moveItem(at: item, to: target)
        if isTop { report.placed.append(target) }
    }
}
