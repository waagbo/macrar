// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import zlib

/// Whether an archive carries the mark of TorrentZip or Torrent7z.
enum TorrentMark {
    case none, intact
    /// Something was changed after the mark was made.
    case changed
}

/// TorrentZip: ZIP archives where the same files always give the same bytes. This follows the trrntzip program, and
/// the description at https://wiki.romvault.com/doku.php?id=torrentzip for names that aren't plain ASCII.
enum TorrentZip {
    private static let marker = "TORRENTZIPPED-"
    /// 24 December 1996, 23:32, on every entry.
    private static let time: UInt16 = 0xBC00, date: UInt16 = 0x2198
    private static let limit32: Int64 = 0xFFFF_FFFF

    // MARK: Recognizing

    static func mark(of url: URL) -> TorrentMark {
        guard let file = try? FileHandle(forReadingFrom: url) else { return .none }
        defer { try? file.close() }
        // The end record with its comment, and in front of it the one that points to the Zip64 record.
        guard let size = try? file.seekToEnd(), size >= 44, let tail = read(file, size - min(size, 64), Int(min(size, 64))) else { return .none }
        let end = tail.suffix(44)
        guard number(end, 0, 4) == 0x0605_4B50, number(end, 20, 2) == 22,
              let comment = String(data: end.suffix(22), encoding: .ascii), comment.hasPrefix(marker) else { return .none }
        var length = number(end, 12, 4), start = number(end, 16, 4)
        if tail.count == 64, number(tail, 0, 4) == 0x0706_4B50 {
            guard let record = read(file, number(tail, 8, 8), 56), number(record, 0, 4) == 0x0606_4B50 else { return .changed }
            length = number(record, 40, 8)
            start = number(record, 48, 8)
        }
        guard start <= size, length <= size - start, let directory = read(file, start, Int(length)) else { return .changed }
        return comment == mark(for: checksum(directory)) ? .intact : .changed
    }

    private static func mark(for checksum: UInt32) -> String { marker + String(format: "%08X", checksum) }

    private static func read(_ file: FileHandle, _ offset: UInt64, _ count: Int) -> Data? {
        guard (try? file.seek(toOffset: offset)) != nil, let data = try? file.read(upToCount: count) ?? Data(), data.count == count else { return nil }
        return data
    }

    private static func number(_ data: Data, _ offset: Int, _ size: Int) -> UInt64 {
        data.dropFirst(offset).prefix(size).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    // MARK: Creating

    private struct Entry {
        var name: [UInt8]
        var isUnicode: Bool
        var item: DiskItem
        var checksum: UInt32 = 0
        var packed: Int64 = 0
        var offset: Int64 = 0
    }

    static func create(_ items: [DiskItem], at output: URL, progress: ProgressHandler) throws {
        let entries = try arrange(items)
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw ExtractionRoot.writeError(output.lastPathComponent)
        }
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        let total = entries.reduce(Int64(0)) { $0 + $1.item.size }
        var done: Int64 = 0, position: Int64 = 0
        var directory = Data()
        for var entry in entries {
            try Task.checkCancellation()
            entry.offset = position
            // The sizes aren't known yet, so the header is written again afterwards.
            let room = header(of: entry).count
            try file.write(contentsOf: Data(count: room))
            (entry.checksum, entry.packed) = try pack(entry.item, to: file) { count in
                done += count
                if total > 0 { progress(Double(done) / Double(total)) }
            }
            try file.seek(toOffset: UInt64(position))
            try file.write(contentsOf: header(of: entry))
            position = Int64(try file.seekToEnd())
            directory += directoryEntry(of: entry)
        }
        try file.write(contentsOf: directory + ending(entries.count, start: position, directory))
    }

    /// Puts the entries in order and drops folders that aren't empty.
    private static func arrange(_ items: [DiskItem]) throws -> [Entry] {
        if let link = items.first(where: { $0.symlink != nil }) {
            throw ArchiveError.unsupported("TorrentZip can’t store links, and “\(link.path)” is one.")
        }
        var used: Set<Substring> = []
        for item in items {
            var parent = item.path[...]
            while let slash = parent.lastIndex(of: "/"), used.insert(parent[..<slash]).inserted { parent = parent[..<slash] }
        }
        var entries = try items.filter { !$0.mode.isFolder || !used.contains($0.path[...]) }.map { item in
            let (name, isUnicode) = encode(item.mode.isFolder ? item.path + "/" : item.path)
            guard name.count <= 0xFFFF else { throw ArchiveError.unsupported("The name “\(item.path)” is too long for a ZIP archive.") }
            return Entry(name: name, isUnicode: isUnicode, item: item)
        }.map { (key: $0.name.map(lowercase), entry: $0) }
        entries.sort { a, b in
            a.key == b.key ? a.entry.name.lexicographicallyPrecedes(b.entry.name) : a.key.lexicographicallyPrecedes(b.key)
        }
        for (a, b) in zip(entries, entries.dropFirst()) where a.entry.name == b.entry.name {
            throw ArchiveError.unsupported("Two files would be called “\(a.entry.item.path)” in the archive.")
        }
        return entries.map(\.entry)
    }

    /// Only A to Z count as letters.
    private static func lowercase(_ byte: UInt8) -> UInt8 { 65...90 ~= byte ? byte + 32 : byte }

    /// Names are in the DOS code page if it has all the characters, and otherwise in UTF-8.
    static func encode(_ name: String) -> (bytes: [UInt8], isUnicode: Bool) {
        let name = name.precomposedStringWithCanonicalMapping
        let dos = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
        if let data = name.data(using: dos), String(data: data, encoding: dos) == name { return ([UInt8](data), false) }
        return ([UInt8](name.utf8), true)
    }

    // MARK: Records

    private static func fields(_ values: (UInt64, Int)...) -> Data {
        var data = Data()
        for (value, size) in values { for byte in 0..<size { data.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(byte)))) } }
        return data
    }

    private static func short(_ value: Int64) -> UInt64 { UInt64(min(value, limit32)) }
    private static func flags(_ entry: Entry) -> UInt64 { entry.isUnicode ? 0x0802 : 0x0002 }

    private static func header(of entry: Entry) -> Data {
        let size = entry.item.size, isBig = size >= limit32
        var data = fields((0x0403_4B50, 4), (isBig ? 45 : 20, 2), (flags(entry), 2), (8, 2), (UInt64(time), 2), (UInt64(date), 2),
                          (UInt64(entry.checksum), 4), (isBig ? 0xFFFF_FFFF : short(entry.packed), 4), (short(size), 4),
                          (UInt64(entry.name.count), 2), (isBig ? 20 : 0, 2))
        data += entry.name
        if isBig { data += fields((1, 2), (16, 2), (UInt64(size), 8), (UInt64(entry.packed), 8)) }
        return data
    }

    private static func directoryEntry(of entry: Entry) -> Data {
        var extra = Data()
        for value in [entry.item.size, entry.packed, entry.offset] where value >= limit32 { extra += fields((UInt64(value), 8)) }
        if !extra.isEmpty { extra = fields((1, 2), (UInt64(extra.count), 2)) + extra }
        return fields((0x0201_4B50, 4), (0, 2), (extra.isEmpty ? 20 : 45, 2), (flags(entry), 2), (8, 2), (UInt64(time), 2), (UInt64(date), 2),
                      (UInt64(entry.checksum), 4), (short(entry.packed), 4), (short(entry.item.size), 4),
                      (UInt64(entry.name.count), 2), (UInt64(extra.count), 2), (0, 2), (0, 2), (0, 2), (0, 4), (short(entry.offset), 4))
            + entry.name + extra
    }

    private static func ending(_ count: Int, start: Int64, _ directory: Data) -> Data {
        let length = Int64(directory.count)
        var data = Data()
        if start >= limit32 || count >= 0xFFFF {
            data += fields((0x0606_4B50, 4), (44, 8), (45, 2), (45, 2), (0, 4), (0, 4), (UInt64(count), 8), (UInt64(count), 8),
                           (UInt64(length), 8), (UInt64(start), 8))
            data += fields((0x0706_4B50, 4), (0, 4), (UInt64(start + length), 8), (1, 4))
        }
        let shortCount = UInt64(min(count, 0xFFFF))
        data += fields((0x0605_4B50, 4), (0, 2), (0, 2), (shortCount, 2), (shortCount, 2), (short(length), 4), (short(start), 4), (22, 2))
        return data + Data(mark(for: checksum(directory)).utf8)
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) }
    }

    // MARK: Compressing

    /// Writes the item's packed contents. zlib's highest level is part of the format, also for nothing at all.
    private static func pack(_ item: DiskItem, to file: FileHandle, progress: (Int64) -> Void) throws -> (UInt32, Int64) {
        var stream = z_stream()
        guard deflateInit2_(&stream, 9, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ArchiveError.failed("There isn’t enough memory to make this archive.")
        }
        defer { deflateEnd(&stream) }
        var room = [UInt8](repeating: 0, count: 1 << 18)
        var sum: uLong = 0, packed: Int64 = 0
        func press(_ input: UnsafeRawBufferPointer, isLast: Bool) throws {
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(input.count)
            repeat {
                let made = try room.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = uInt(output.count)
                    guard deflate(&stream, isLast ? Z_FINISH : Z_NO_FLUSH) != Z_STREAM_ERROR else {
                        throw ArchiveError.failed("“\(item.path)” couldn’t be packed.")
                    }
                    return output.count - Int(stream.avail_out)
                }
                if made > 0 { try file.write(contentsOf: room[..<made]) }
                packed += Int64(made)
            } while stream.avail_out == 0
        }
        if item.mode.isRegular {
            try item.read { input in
                sum = crc32(sum, input.bindMemory(to: UInt8.self).baseAddress, uInt(input.count))
                try press(input, isLast: false)
                progress(Int64(input.count))
            }
        }
        try press(UnsafeRawBufferPointer(start: nil, count: 0), isLast: true)
        return (UInt32(sum), packed)
    }
}
