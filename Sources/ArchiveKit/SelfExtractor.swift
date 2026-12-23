// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Windows programs that carry an archive behind the program itself. MacRAR reads the archive
/// and never runs the program.
enum SelfExtractor {
    enum Kind: CaseIterable {
        case rar, sevenZip, zip

        var signature: Data {
            switch self {
            case .rar: Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])
            case .sevenZip: Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
            case .zip: Data([0x50, 0x4B, 0x03, 0x04])
            }
        }
    }

    static func kind(of url: URL) -> Kind? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 2), head == Data("MZ".utf8),
              let more = try? file.read(upToCount: 1 << 14) else { return nil }
        // The program may mention these signatures itself, so only look behind it.
        guard let end = programEnd(head + more), (try? file.seek(toOffset: end)) != nil,
              let rest = try? file.read(upToCount: 1 << 20) else { return nil }
        // Some have settings before the archive. Whatever comes first is the outermost archive.
        return Kind.allCases.compactMap { kind in rest.range(of: kind.signature).map { (kind, $0.lowerBound) } }
            .min { $0.1 < $1.1 }?.0
    }

    /// Where the last section of a Windows program ends, from its header.
    private static func programEnd(_ head: Data) -> UInt64? {
        func number(at offset: Int, bytes: Int) -> Int? {
            guard offset >= 0, offset + bytes <= head.count else { return nil }
            return (0..<bytes).reduce(0) { $0 | Int(head[head.startIndex + offset + $1]) << (8 * $1) }
        }
        guard let pe = number(at: 0x3C, bytes: 4), number(at: pe, bytes: 4) == 0x4550,
              let count = number(at: pe + 6, bytes: 2), let optional = number(at: pe + 20, bytes: 2) else { return nil }
        var end = 0
        for section in 0..<count {
            let entry = pe + 24 + optional + section * 40
            guard let size = number(at: entry + 16, bytes: 4), let start = number(at: entry + 20, bytes: 4) else { return nil }
            if size > 0 { end = max(end, start + size) }
        }
        return end > 0 ? UInt64(end) : nil
    }
}
