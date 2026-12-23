// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Unpacks .lz4 files, following the published LZ4 frame and block formats
/// (github.com/lz4/lz4/tree/dev/doc). Every length in the file is checked before it's used.
struct LZ4Decoder: StreamDecoder {
    static let magic: UInt32 = 0x184D2204, oldMagic: UInt32 = 0x184C2102
    /// How far back a block may refer.
    private static let reach = 64 << 10

    private struct Frame {
        var hasLinkedBlocks = false, hasBlockChecksums = false, hasChecksum = false, isOld = false
        var blockSize: Int
        var size: UInt64?
        var done: UInt64 = 0
        var checksum = XXH32()
    }

    private let file: StreamFile
    private var frame: Frame?
    private var pendingMagic: UInt32?
    /// Up to 64 KB of earlier output, then the current block.
    private var window: [UInt8] = []
    private var end = 0

    init(_ file: StreamFile) { self.file = file }

    mutating func next(_ body: (UnsafeRawBufferPointer) -> Void) throws -> Bool {
        while true {
            if frame == nil { guard try startFrame() else { return false } }
            guard let size = try unpackBlock() else { frame = nil; continue }
            guard size > 0 else { continue }
            window.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[end - size..<end])) }
            return true
        }
    }

    /// Reads up to the first block of the next frame. Returns false at the end of the file.
    private mutating func startFrame() throws -> Bool {
        var next = pendingMagic
        pendingMagic = nil
        if next == nil { next = try file.number(orEnd: true) }
        guard let magic = next else { return false }
        if StreamKind.isSkippable(magic) {
            try file.skip(Int(try file.number()))
            return try startFrame()
        }
        if magic == Self.oldMagic {
            frame = Frame(isOld: true, blockSize: 8 << 20)
        } else {
            guard magic == Self.magic else { throw ArchiveError.damaged("There is something else after the end of the data.") }
            var header = try file.bytes(2)
            let flags = header[0], sizes = [4: 64 << 10, 5: 256 << 10, 6: 1 << 20, 7: 4 << 20]
            guard flags >> 6 == 1, flags & 2 == 0, header[1] & 0x8F == 0, let blockSize = sizes[Int(header[1] >> 4)] else {
                throw ArchiveError.unsupported("This LZ4 file is of a newer kind than MacRAR knows.")
            }
            var made = Frame(hasLinkedBlocks: flags & 0x20 == 0, hasBlockChecksums: flags & 0x10 != 0,
                             hasChecksum: flags & 4 != 0, blockSize: blockSize)
            if flags & 8 != 0 {
                let size = try file.bytes(8)
                made.size = size.reversed().reduce(0) { $0 << 8 | UInt64($1) }
                header += size
            }
            if flags & 1 != 0 { throw ArchiveError.unsupported("This file needs a separate dictionary, which MacRAR can’t use.") }
            guard try file.bytes(1)[0] == UInt8(truncatingIfNeeded: XXH32.hash(header) >> 8) else { throw Self.badChecksum }
            frame = made
        }
        let needed = Self.reach + frame!.blockSize
        if window.count != needed { window = [UInt8](repeating: 0, count: needed) }
        end = 0
        return true
    }

    /// Unpacks one block to the window and returns its size, or nil after the frame's last one.
    private mutating func unpackBlock() throws -> Int? {
        let isOld = frame!.isOld
        guard let header = try file.number(orEnd: isOld) else { return nil }
        if isOld, header == Self.oldMagic || header == Self.magic || StreamKind.isSkippable(header) {
            pendingMagic = header
            return nil
        }
        if !isOld, header == 0 {
            if let size = frame!.size, size != frame!.done { throw ArchiveError.damaged("Some of the data is missing.") }
            if frame!.hasChecksum, try file.number() != frame!.checksum.value { throw Self.badChecksum }
            return nil
        }
        let isStored = !isOld && header >> 31 == 1
        let size = isOld ? Int(header) : Int(header & 0x7FFF_FFFF)
        // Old frames may hold blocks that grew a little.
        guard size > 0, size <= frame!.blockSize + (isOld ? frame!.blockSize / 255 + 16 : 0) else { throw Self.damaged }
        let block = try file.bytes(size)
        if frame!.hasBlockChecksums, try file.number() != XXH32.hash(block) { throw Self.badChecksum }

        // Keep the last 64 KB if this block may refer to them.
        let kept = frame!.hasLinkedBlocks ? min(end, Self.reach) : 0
        let blockSize = frame!.blockSize, last = end
        end = try window.withUnsafeMutableBufferPointer { window in
            if kept > 0, last > kept { memmove(window.baseAddress!, window.baseAddress! + last - kept, kept) }
            let space = UnsafeMutableBufferPointer(rebasing: window[..<(kept + blockSize)])
            return try block.withUnsafeBufferPointer { block in
                guard isStored else { return try Self.unpack(block, into: space, at: kept) }
                memcpy(space.baseAddress! + kept, block.baseAddress!, block.count) // at most blockSize, checked above
                return kept + block.count
            }
        }
        let made = end - kept
        frame!.done += UInt64(made)
        if frame!.hasChecksum { window.withUnsafeBufferPointer { frame!.checksum.add(UnsafeBufferPointer(rebasing: $0[kept..<kept + made])) } }
        return made
    }

    /// A block is a row of: some bytes as they are, then a copy of something earlier.
    /// Returns where the output ends.
    private static func unpack(_ block: UnsafeBufferPointer<UInt8>, into space: UnsafeMutableBufferPointer<UInt8>, at start: Int) throws -> Int {
        guard let source = block.baseAddress, let target = space.baseAddress else { throw damaged }
        var position = 0, end = start
        func length(_ first: Int) throws -> Int {
            var total = first
            guard first == 15 else { return total }
            while true {
                guard position < block.count else { throw damaged }
                let more = Int(block[position])
                position += 1
                total += more
                if more < 255 { return total }
            }
        }
        while position < block.count {
            let token = Int(block[position])
            position += 1
            let plain = try length(token >> 4)
            guard plain <= block.count - position, plain <= space.count - end else { throw damaged }
            memcpy(target + end, source + position, plain)
            position += plain
            end += plain
            if position == block.count { return end } // the last row has no copy

            guard block.count - position >= 2 else { throw damaged }
            let distance = Int(block[position]) | Int(block[position + 1]) << 8
            position += 2
            let count = try length(token & 15) + 4
            guard distance > 0, distance <= end, count <= space.count - end else { throw damaged }
            if distance >= count {
                memcpy(target + end, target + end - distance, count)
            } else { // it overlaps itself, which repeats a pattern
                for index in end..<end + count { target[index] = target[index - distance] }
            }
            end += count
        }
        throw damaged
    }

    private static let damaged = ArchiveError.damaged("The LZ4 data doesn’t make sense.")
    private static let badChecksum = ArchiveError.damaged("A checksum doesn’t match.")
}

/// The checksum LZ4 uses (github.com/Cyan4973/xxHash/blob/dev/doc/xxhash_spec.md).
struct XXH32 {
    private static let p1: UInt32 = 0x9E3779B1, p2: UInt32 = 0x85EBCA77, p3: UInt32 = 0xC2B2AE3D
    private static let p4: UInt32 = 0x27D4EB2F, p5: UInt32 = 0x165667B1

    private var lanes: SIMD4<UInt32> = [p1 &+ p2, p2, 0, 0 &- p1]
    private var rest: [UInt8] = []
    private var total: UInt64 = 0

    static func hash(_ bytes: [UInt8]) -> UInt32 {
        var state = XXH32()
        bytes.withUnsafeBufferPointer { state.add($0) }
        return state.value
    }

    private static func turn(_ value: SIMD4<UInt32>, _ bits: UInt32) -> SIMD4<UInt32> { value &<< bits | value &>> (32 - bits) }
    private static func turn(_ value: UInt32, _ bits: UInt32) -> UInt32 { value << bits | value >> (32 - bits) }

    private mutating func stripe(_ raw: UnsafeRawPointer) {
        let input = raw.loadUnaligned(as: SIMD4<UInt32>.self)
        lanes = Self.turn(lanes &+ input &* Self.p2, 13) &* Self.p1
    }

    mutating func add(_ bytes: UnsafeBufferPointer<UInt8>) {
        total += UInt64(bytes.count)
        var position = 0
        if !rest.isEmpty {
            position = min(16 - rest.count, bytes.count)
            rest += bytes[..<position]
            guard rest.count == 16 else { return }
            rest.withUnsafeBytes { stripe($0.baseAddress!) }
            rest.removeAll(keepingCapacity: true)
        }
        while bytes.count - position >= 16 {
            stripe(UnsafeRawPointer(bytes.baseAddress! + position))
            position += 16
        }
        rest += bytes[position...]
    }

    var value: UInt32 {
        var hash = total < 16 ? Self.p5
            : Self.turn(lanes[0], 1) &+ Self.turn(lanes[1], 7) &+ Self.turn(lanes[2], 12) &+ Self.turn(lanes[3], 18)
        hash &+= UInt32(truncatingIfNeeded: total)
        var position = 0
        while rest.count - position >= 4 {
            let word = (0..<4).reduce(UInt32(0)) { $0 | UInt32(rest[position + $1]) << UInt32(8 * $1) }
            hash = Self.turn(hash &+ word &* Self.p3, 17) &* Self.p4
            position += 4
        }
        for byte in rest[position...] { hash = Self.turn(hash &+ UInt32(byte) &* Self.p5, 11) &* Self.p1 }
        hash = (hash ^ hash >> 15) &* Self.p2
        hash = (hash ^ hash >> 13) &* Self.p3
        return hash ^ hash >> 16
    }
}
