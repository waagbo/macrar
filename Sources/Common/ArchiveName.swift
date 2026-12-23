// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What a file name says about an archive. The Finder extension can't read files, so it only has names.
public enum ArchiveName {
    private static let extensions: Set<String> = [
        "rar", "zip", "7z", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "zst", "tzst", "lz4", "lzma",
        "iso", "cab", "xar", "cpio", "lzh", "lha", "jar", "cbr", "cbz",
    ]

    public static func isArchive(_ name: String) -> Bool {
        let suffix = (name as NSString).pathExtension.lowercased()
        return extensions.contains(suffix) || isSplitSevenZip(name)
            || suffix.range(of: #"^[rs]\d\d$"#, options: .regularExpression) != nil
    }

    /// Whether the name looks like "photos.7z.001".
    public static func isSplitSevenZip(_ name: String) -> Bool { range(#"\.7z\.\d{3,}$"#, in: name) != nil }

    /// Splits off the extension and keeps pairs such as ".tar.gz" together.
    public static func split(_ name: String) -> (stem: String, suffix: String) {
        let ns = name as NSString
        guard !ns.pathExtension.isEmpty, !ns.deletingPathExtension.isEmpty else { return (name, "") }
        let stem = ns.deletingPathExtension
        if (stem as NSString).pathExtension.lowercased() == "tar" {
            let base = (stem as NSString).deletingPathExtension
            return (base, String(name.dropFirst(base.count)))
        }
        return (stem, "." + ns.pathExtension)
    }

    /// The folder name to extract an archive into: "photos.part1.rar", "photos.r00" and
    /// "photos.7z.001" all become "photos".
    public static func base(_ name: String) -> String {
        if let suffix = range(#"\.7z\.\d{3,}$"#, in: name) { return String(name[..<suffix.lowerBound]) }
        let stem = split(name).stem
        guard let part = range(#"\.part\d+$"#, in: stem) else { return stem }
        return String(stem[..<part.lowerBound])
    }

    /// The name of the first part of a split archive. Any other name comes back as it is.
    public static func firstVolume(_ name: String) -> String {
        if let part = range(#"\.part\d+\.rar$"#, in: name) {
            let width = name[part].filter(\.isNumber).count
            return name[..<part.lowerBound] + ".part" + String(repeating: "0", count: width - 1) + "1" + name.suffix(4)
        }
        // Old sets are named .rar, .r00, .r01 and so on, with .s00 after .r99.
        if let part = range(#"\.[r-z]\d\d$"#, in: name) { return name[..<part.lowerBound] + ".rar" }
        if let part = range(#"\.7z\.\d{3,}$"#, in: name) {
            let digits = name[part].count - ".7z.".count
            return name.dropLast(digits) + String(repeating: "0", count: digits - 1) + "1"
        }
        return name
    }

    private static func range(_ pattern: String, in name: String) -> Range<String.Index>? {
        name.range(of: pattern, options: [.regularExpression, .caseInsensitive])
    }
}
