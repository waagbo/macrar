// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SevenZip

/// Compressed streams that the libarchive in macOS would need outside programs for.
enum StreamKind {
    case zstd, lz4

    static let zstdMagic: UInt32 = 0xFD2F_B528

    /// Both formats allow blocks of other data, which readers should jump over.
    static func isSkippable(_ magic: UInt32) -> Bool { magic & 0xFFFF_FFF0 == 0x184D_2A50 }

    init?(of url: URL) {
        guard let file = try? StreamFile(url) else { return nil }
        // Jump over what comes before the first real frame, within reason.
        for _ in 0..<64 {
            guard let magic = try? file.number(orEnd: true) else { return nil }
            switch magic {
            case Self.zstdMagic: self = .zstd; return
            case LZ4Decoder.magic, LZ4Decoder.oldMagic: self = .lz4; return
            case let other where Self.isSkippable(other):
                guard let size = try? file.number(), (try? file.skip(Int(size))) != nil else { return nil }
            default: return nil
            }
        }
        return nil
    }
}

protocol StreamDecoder {
    /// Hands over the next piece, which is only valid during the call. Returns false at the end.
    mutating func next(_ body: (UnsafeRawBufferPointer) -> Void) throws -> Bool
}

/// Reads a file from start to end in exact amounts.
final class StreamFile {
    private let handle: FileHandle

    init(_ url: URL) throws { handle = try FileHandle(forReadingFrom: url) }
    deinit { try? handle.close() }

    static let cutShort = ArchiveError.damaged("The file ends too early.")

    func some(_ limit: Int) throws -> Data { try autoreleasepool { try handle.read(upToCount: limit) ?? Data() } }

    func bytes(_ count: Int) throws -> [UInt8] {
        let data = try some(count)
        guard data.count == count else { throw Self.cutShort }
        return [UInt8](data)
    }

    func number() throws -> UInt32 {
        guard let number = try number(orEnd: false) else { throw Self.cutShort }
        return number
    }

    /// A little-endian number, or nil if the file ends right here and may do so.
    func number(orEnd mayEnd: Bool) throws -> UInt32? {
        let data = try some(4)
        if data.isEmpty, mayEnd { return nil }
        guard data.count == 4 else { throw Self.cutShort }
        return data.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    func skip(_ count: Int) throws {
        let target = try handle.offset() + UInt64(count)
        guard try handle.seekToEnd() >= target else { throw Self.cutShort }
        try handle.seek(toOffset: target)
    }
}

/// Unpacks .zst files with the decoder from the 7-Zip source.
final class ZstdDecoder: StreamDecoder {
    private let file: StreamFile
    private let stream: OpaquePointer
    private let input = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 << 10, alignment: 16)
    private var position = 0, limit = 0
    private var isAtEnd = false

    init(_ file: StreamFile) throws {
        guard let stream = sz_zstd_open() else { throw ArchiveError.failed("There isn’t enough free memory.") }
        self.stream = stream
        self.file = file
    }

    deinit {
        sz_zstd_close(stream)
        input.deallocate()
    }

    func next(_ body: (UnsafeRawBufferPointer) -> Void) throws -> Bool {
        while true {
            if position == limit, !isAtEnd {
                let data = try file.some(input.count)
                data.copyBytes(to: input)
                (position, limit, isAtEnd) = (0, data.count, data.isEmpty)
            }
            var used = 0, size = 0, output: UnsafeRawPointer?, wantsInput = false
            try check(sz_zstd_decode(stream, input.baseAddress! + position, limit - position, &used, &output, &size, &wantsInput))
            position += used
            if size > 0 {
                body(UnsafeRawBufferPointer(start: output, count: size))
                return true
            }
            if isAtEnd, wantsInput {
                try check(sz_zstd_finish(stream))
                return false
            }
        }
    }

    private func check(_ status: SZStatus) throws {
        switch status {
        case SZ_SUCCESS: return
        case SZ_NO_MEMORY: throw ArchiveError.failed("There isn’t enough free memory.")
        case SZ_UNSUPPORTED: throw ArchiveError.unsupported("This file needs a separate dictionary or a newer version of Zstandard than MacRAR has.")
        case SZ_CUT_SHORT: throw StreamFile.cutShort
        default: throw ArchiveError.damaged("The Zstandard data doesn’t make sense.")
        }
    }
}

/// Feeds an unpacked stream to libarchive.
final class StreamSource {
    private var decoder: StreamDecoder
    private var buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
    /// What went wrong. libarchive itself only learns that something did.
    private(set) var failure: Error?

    init(_ url: URL, _ kind: StreamKind) throws {
        let file = try StreamFile(url)
        decoder = switch kind {
        case .zstd: try ZstdDecoder(file)
        case .lz4: LZ4Decoder(file)
        }
    }

    deinit { buffer.deallocate() }

    /// The next piece, valid until the next call. Empty at the end, nil if it failed.
    func next() -> UnsafeRawBufferPointer? {
        do {
            try Task.checkCancellation()
            var count = 0
            _ = try decoder.next { piece in
                if piece.count > buffer.count {
                    buffer.deallocate()
                    buffer = .allocate(byteCount: piece.count, alignment: 16)
                }
                buffer.copyMemory(from: piece)
                count = piece.count
            }
            return UnsafeRawBufferPointer(rebasing: buffer[0..<count])
        } catch {
            failure = error
            return nil
        }
    }
}
