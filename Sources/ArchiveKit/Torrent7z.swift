// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Torrent7z
import zlib

/// Torrent7z: 7z archives where the same files always give the same bytes. The original is 7-Zip 4.65 with fixed
/// settings and a signature at the end, so this puts everything in the order that version did, on Windows.
enum Torrent7zBackend {
    private static let start = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
    private static let seed: [UInt8] = [0xA9, 0x9F, 0xD1, 0x57, 0x08, 0xA9, 0xD7, 0xEA, 0x29, 0x64, 0xB2, 0x36, 0x1B, 0x83, 0x52, 0x33]
    private static let program = Array("torrent7z_0.9beta".utf8)
    private static let signatureSize: UInt64 = 38

    // MARK: Signature

    static func mark(of url: URL) -> TorrentMark {
        guard let file = try? FileHandle(forReadingFrom: url), let size = try? file.seekToEnd() else { return .none }
        defer { try? file.close() }
        guard size >= 32 + signatureSize, (try? read(file, 0, 6)) == start,
              let signature = try? read(file, size - signatureSize, 38) else { return .none }
        let note = [UInt8](signature.dropFirst(4)), flags = note[16]
        // 1 is always there. 2 is for a single item, and 4 if its name was left out.
        guard Array(note[..<16]) == seed, Array(note[17...]) == program, [1, 3, 7].contains(flags) else { return .none }
        return (try? sign(file, size - signatureSize, flags)) == signature ? .intact : .changed
    }

    /// Covers both ends of the archive and its size. The end holds the checksum of everything else.
    private static func sign(_ file: FileHandle, _ size: UInt64, _ flags: UInt8) throws -> Data {
        let note = seed + [flags] + program
        let count = Int(min(size, 128)), padding = Data(count: 128 - count)
        var covered = try read(file, 0, count) + padding
        covered += try read(file, size - UInt64(count), count) + padding
        covered += number(size, 8) + Data(repeating: 0xFF, count: 4) + note
        return number(UInt64(checksum(covered)), 4) + note
    }

    private static func read(_ file: FileHandle, _ offset: UInt64, _ count: Int) throws -> Data {
        try file.seek(toOffset: offset)
        return try file.read(upToCount: count) ?? Data()
    }

    // MARK: Creating

    private struct Item {
        var disk: DiskItem
        /// The name in UTF-16, and in capitals for comparing.
        var name: [UInt16], capitals: [UInt16]
        var nameStart = 0, extensionStart = 0, type = 0
        var checksum: UInt32 = 0

        init(_ disk: DiskItem) {
            self.disk = disk
            name = Array(disk.path.precomposedStringWithCanonicalMapping.utf16)
            capitals = name.map(Torrent7zBackend.capital)
            nameStart = (name.lastIndex(of: 0x2F) ?? -1) + 1
            extensionStart = name.lastIndex(of: 0x2E).map { $0 < nameStart ? name.count : $0 + 1 } ?? name.count
            let suffix = String(decoding: name[extensionStart...], as: UTF16.self).lowercased()
            if !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 < 0x80 }) { type = (fileTypes.firstIndex(of: suffix) ?? fileTypes.count) + 1 }
        }

        var isFolder: Bool { disk.mode.isFolder }
        var isProgram: Bool { [[68, 76, 76], [69, 88, 69], [79, 67, 88], [83, 70, 88], [83, 89, 83]].contains(capitals[extensionStart...]) } // DLL EXE OCX SFX SYS
    }

    private struct Block {
        var files: [Item]
        var packed: T7Block
        var isFiltered: Bool
    }

    static func create(_ disk: [DiskItem], at output: URL, stop: StopFlag, progress: @escaping ProgressHandler) throws {
        if let link = disk.first(where: { $0.symlink != nil }) {
            throw ArchiveError.unsupported("Torrent7z can’t store links, and “\(link.path)” is one.")
        }
        let items = disk.map(Item.init)
        guard items.contains(where: { !$0.isFolder }) else { throw ArchiveError.unsupported("A Torrent7z archive needs at least one file.") }
        var seen: Set<[UInt16]> = []
        if let clash = items.first(where: { !seen.insert($0.capitals).inserted }) {
            throw ArchiveError.unsupported("Torrent7z doesn’t tell capital letters from small ones, and more than one item is called “\(clash.disk.path)”.")
        }

        let full = items.filter { $0.disk.size > 0 }.sorted(by: comesFirst)
        let empty = items.filter { $0.disk.size == 0 }.sorted { a, b in
            if a.isFolder != b.isFolder { return b.isFolder }
            // Folders are in reverse, so what's inside one comes before it.
            return a.isFolder ? compare(a.capitals[...], b.capitals[...]) > 0 : compare(a.capitals[...], b.capitals[...]) < 0
        }
        let sizes = items.filter { !$0.isFolder }.map(\.disk.size), total = sizes.reduce(0, +)
        let dictionary = reduced(dictionary(for: sizes), for: max(total, 1 << 16))
        let mostFiles = (sizes.count + 128 + 1023) / 1024 * 1024

        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw ExtractionRoot.writeError(output.lastPathComponent)
        }
        let file = try FileHandle(forUpdating: output)
        defer { try? file.close() }
        try file.write(contentsOf: Data(count: 32))

        var blocks: [Block] = []
        var done: Int64 = 0
        for isFiltered in [false, true] {
            var rest = full.filter { $0.isProgram == isFiltered }[...]
            guard !rest.isEmpty else { continue }
            guard let packer = t7_open(dictionary, isFiltered ? reduced(1 << 20, for: max(total, 1 << 16)) : 0) else {
                throw ArchiveError.failed(noMemory)
            }
            defer { t7_close(packer) }
            while !rest.isEmpty {
                var count = 0, size: Int64 = 0
                while count < min(rest.count, mostFiles) {
                    size += rest[rest.startIndex + count].disk.size
                    if size > 4 << 30 { break }
                    count += 1
                }
                var files = Array(rest.prefix(max(1, count)))
                rest = rest.dropFirst(files.count)
                let before = done
                let block = try pack(&files, with: packer, to: file, stop: stop) { count in
                    if total > 0 { progress(min(1, Double(before + count) / Double(total))) }
                }
                done += files.reduce(0) { $0 + $1.disk.size }
                blocks.append(Block(files: files, packed: block, isFiltered: isFiltered))
            }
        }

        var position = try file.seekToEnd() - 32
        var list = fileList(blocks.flatMap(\.files) + empty, blocks)
        // Leaves the list as it is if there's only one item.
        if items.count > 1 {
            let (data, properties) = try packHeader(list)
            try file.write(contentsOf: data)
            list = Data([0x17]) + packInfo(at: position, [UInt64(data.count)])
                + unpackInfo([Data([1, 0x23, 3, 1, 1, 5]) + properties], [[UInt64(list.count)]], checksums: [checksum(list)]) + Data([0])
            position += UInt64(data.count)
        }
        try file.write(contentsOf: list)
        let pointer = number(position, 8) + number(UInt64(list.count), 8) + number(UInt64(checksum(list)), 4)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: start + [0, 3] + number(UInt64(checksum(pointer)), 4) + pointer)
        let size = try file.seekToEnd()
        let signature = try sign(file, size, items.count == 1 ? 3 : 1)
        try file.seekToEnd()
        try file.write(contentsOf: signature)
    }

    private static let noMemory = "There isn’t enough memory to make this archive."

    private static func pack(_ items: inout [Item], with packer: OpaquePointer, to file: FileHandle, stop: StopFlag,
                             progress: @escaping (Int64) -> Void) throws -> T7Block {
        final class Watcher {
            let stop: StopFlag, progress: (Int64) -> Void
            init(_ stop: StopFlag, _ progress: @escaping (Int64) -> Void) { self.stop = stop; self.progress = progress }
        }
        let watcher = Watcher(stop, progress), strings = CStrings()
        var files = items.map { T7File(path: strings.add($0.disk.url.path), size: UInt64($0.disk.size), checksum: 0) }
        var block = T7Block(), failed = 0
        let report = T7Progress(context: Unmanaged.passUnretained(watcher).toOpaque()) { context, done in
            let watcher = Unmanaged<Watcher>.fromOpaque(context!).takeUnretainedValue()
            watcher.progress(Int64(clamping: done))
            return !watcher.stop.isSet
        }
        let status = withExtendedLifetime((watcher, strings)) {
            t7_pack(packer, &files, files.count, file.fileDescriptor, report, &block, &failed)
        }
        let code = errno
        switch status {
        case T7_SUCCESS: break
        case T7_STOPPED: throw CancellationError()
        case T7_CHANGED: throw ArchiveError.failed("“\(items[failed].disk.path)” changed while it was being added. Try again.")
        case T7_DISK_ERROR: throw ArchiveError.failed("“\(items[failed].disk.path)” couldn’t be packed: \(String(cString: strerror(code))).")
        case T7_NO_MEMORY: throw ArchiveError.failed(noMemory)
        default: throw ArchiveError.failed("The archive couldn’t be made.")
        }
        for index in items.indices { items[index].checksum = files[index].checksum }
        return block
    }

    // MARK: Order

    private static func compare(_ a: ArraySlice<UInt16>, _ b: ArraySlice<UInt16>) -> Int {
        a.elementsEqual(b) ? 0 : a.lexicographicallyPrecedes(b) ? -1 : 1
    }

    /// Similar files go together: first by the kind of file, then by name wherever they are.
    private static func comesFirst(_ a: Item, _ b: Item) -> Bool {
        if a.type != b.type { return a.type < b.type }
        for order in [compare(a.capitals[a.extensionStart...], b.capitals[b.extensionStart...]),
                      compare(a.capitals[a.nameStart...], b.capitals[b.nameStart...])] where order != 0 { return order < 0 }
        if a.disk.size != b.disk.size { return a.disk.size < b.disk.size }
        return compare(a.capitals[...], b.capitals[...]) < 0
    }

    /// Windows changes one UTF-16 unit at a time, and only if the small letter is what the capital turns back into.
    private static func capital(_ unit: UInt16) -> UInt16 {
        if unit < 0x80 { return 97...122 ~= unit ? unit - 32 : unit }
        guard let letter = Unicode.Scalar(unit), let upper = single(letter.properties.uppercaseMapping),
              let small = Unicode.Scalar(upper), single(small.properties.lowercaseMapping) == unit else { return unit }
        return upper
    }

    private static func single(_ text: String) -> UInt16? { text.utf16.count == 1 ? text.utf16.first : nil }

    // MARK: Settings

    /// The original's own rule, in megabytes. `least` is always 0 there because it starts that way.
    private static func dictionary(for sizes: [Int64]) -> UInt32 {
        func megabytes(_ size: Int64) -> Int64 { (size + (1 << 20) - 1) >> 20 }
        let sum = sizes.reduce(0, +), most = megabytes(sizes.max() ?? 0), least: Int64 = 0
        let average = megabytes(sum / Int64(max(1, sizes.count)))
        var size: Int64 = 0
        if sizes.count > 1, most - average <= average - least {
            size = (megabytes(sum) + 3) / 4 * 4 / 2
            if most < 60 { size = min(size, 64) }
        }
        return UInt32(min(max(16, size), 80)) << 20
    }

    /// 7-Zip doesn't use a larger dictionary than the data needs. The sizes it tries are 2 and 3 times powers of 2.
    private static func reduced(_ dictionary: UInt32, for size: Int64) -> UInt32 {
        var fitting: Int64 = 1 << 10
        while true {
            let step = fitting >> 1
            if fitting >= size { break }
            fitting += step
            if fitting >= size { break }
            if fitting >= 3 << 30 { return dictionary }
            fitting += step
        }
        return UInt32(min(Int64(dictionary), fitting))
    }

    // MARK: The list of files

    private static func packHeader(_ list: Data) throws -> (Data, Data) {
        var packed: UnsafeMutablePointer<UInt8>?, size = 0
        var properties = [UInt8](repeating: 0, count: 5)
        let status = list.withUnsafeBytes {
            t7_pack_header($0.baseAddress, $0.count, reduced(1 << 20, for: Int64($0.count)), &packed, &size, &properties)
        }
        guard status == T7_SUCCESS, let packed else { throw ArchiveError.failed(noMemory) }
        defer { free(packed) }
        return (Data(bytes: packed, count: size), Data(properties))
    }

    private static func fileList(_ items: [Item], _ blocks: [Block]) -> Data {
        var data = Data([1])
        if !blocks.isEmpty {
            data.append(4)
            data += packInfo(at: 0, blocks.flatMap { block in
                let (main, calls, jumps, choices) = block.packed.packed
                return block.isFiltered ? [main, choices, calls, jumps] : [main]
            })
            data += unpackInfo(blocks.map(method(of:)), blocks.map { block in
                let (main, calls, jumps) = block.packed.unpacked
                return block.isFiltered ? [jumps, calls, main, UInt64(block.files.reduce(0) { $0 + $1.disk.size })] : [main]
            }, checksums: [])
            data.append(8)
            if blocks.contains(where: { $0.files.count != 1 }) {
                data.append(0x0D)
                for block in blocks { data += compact(UInt64(block.files.count)) }
            }
            // The last size in a block follows from the block's own size.
            let sizes = blocks.flatMap { $0.files.dropLast() }
            if !sizes.isEmpty { data.append(9) }
            for item in sizes { data += compact(UInt64(item.disk.size)) }
            data += checksums(blocks.flatMap { $0.files.map(\.checksum) }) + [0, 0]
        }

        data.append(5)
        data += compact(UInt64(items.count))
        let empty = items.filter { $0.disk.size == 0 }
        if !empty.isEmpty {
            data += property(0x0E, bits(items.map { $0.disk.size == 0 }))
            if empty.contains(where: { !$0.isFolder }) { data += property(0x0F, bits(empty.map { !$0.isFolder })) }
        }
        var names = Data([0]), attributes = Data([1, 0])
        for item in items {
            for unit in item.name + [0] { names += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
            attributes += [item.isFolder ? 0x10 : 0, 0, 0, 0]
        }
        return data + property(0x11, names) + property(0x15, attributes) + [0, 0]
    }

    /// How a block was packed, with the steps for unpacking it.
    private static func method(of block: Block) -> Data {
        let settings = withUnsafeBytes(of: block.packed.properties) { all in stride(from: 0, to: 15, by: 5).map { Data(all[$0..<$0 + 5]) } }
        func lzma(_ stream: Int) -> Data { Data([0x23, 3, 1, 1, 5]) + settings[stream] }
        guard block.isFiltered else { return Data([1]) + lzma(0) }
        // The filter puts the streams from the three LZMA steps together, along with the choices, which go to it directly.
        return Data([4]) + lzma(2) + lzma(1) + lzma(0) + [0x14, 3, 3, 1, 0x1B, 4, 1] + [5, 0, 4, 1, 3, 2] + [2, 6, 1, 0]
    }

    private static func packInfo(at position: UInt64, _ sizes: [UInt64]) -> Data {
        Data([6]) + compact(position) + compact(UInt64(sizes.count)) + [9] + sizes.map(compact).joined() + [0]
    }

    private static func unpackInfo(_ methods: [Data], _ sizes: [[UInt64]], checksums sums: [UInt32]) -> Data {
        Data([7, 0x0B]) + compact(UInt64(methods.count)) + [0] + methods.joined() + [0x0C] + sizes.joined().map(compact).joined()
            + (sums.isEmpty ? Data() : checksums(sums)) + [0]
    }

    private static func checksums(_ values: [UInt32]) -> Data { Data([0x0A, 1]) + values.map { number(UInt64($0), 4) }.joined() }

    private static func property(_ kind: UInt8, _ content: Data) -> Data { Data([kind]) + compact(UInt64(content.count)) + content }

    private static func bits(_ values: [Bool]) -> Data {
        var bytes = Data(count: (values.count + 7) / 8)
        for (index, value) in values.enumerated() where value { bytes[index / 8] |= 0x80 >> UInt8(index % 8) }
        return bytes
    }

    /// 7z's own way to write a number: the first byte tells how many more there are.
    private static func compact(_ value: UInt64) -> Data {
        for extra in 0..<8 where value < 1 << UInt64(7 * (extra + 1)) {
            let first = UInt8(truncatingIfNeeded: ~(0xFF >> extra)) | UInt8(value >> UInt64(8 * extra))
            return Data([first]) + number(value, extra)
        }
        return Data([0xFF]) + number(value, 8)
    }

    private static func number(_ value: UInt64, _ size: Int) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) })
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) }
    }

    /// 7-Zip 4.65's list of extensions, which decides what goes next to what. Two are there twice.
    private static let fileTypes = """
        lzma 7z ace arc arj bz bz2 deb lzo lzx gz pak rpm sit tgz tbz tbz2 tgz cab ha lha lzh rar zoo zip jar ear war
        msi 3gp avi mov mpeg mpg mpe wmv aac ape fla flac la mp3 m4a mp4 ofr ogg pac ra rm rka shn swa tta wv wma wav
        swf chm hxi hxs gif jpeg jpg jp2 png tiff bmp ico psd psp awg ps eps cgm dxf svg vrml wmf emf ai md cad dwg
        pps key sxi max 3ds iso bin nrg mdf img pdi tar cpio xpi vfd vhd vud vmc vsv vmdk dsk nvram vmem vmsd vmsn
        vmss vmtm inl inc idl acf asa h hpp hxx c cpp cxx rc java cs pas bas vb cls ctl frm dlg def f77 f f90 f95 asm
        sql manifest dep mak clw csproj vcproj sln dsp dsw class bat cmd xml xsd xsl xslt hxk hxc htm html xhtml xht
        mht mhtml htw asp aspx css cgi jsp shtml awk sed hta js php php3 php4 php5 phptml pl pm py pyo rb sh tcl vbs
        text txt tex ans asc srt reg ini doc docx mcw dot rtf hlp xls xlr xlt xlw ppt pdf sxc sxd sxi sxg sxw stc sti
        stw stm odt ott odg otg odp otp ods ots odf abw afp cwk lwp wpd wps wpt wrf wri abf afm bdf fon mgf otf pcf
        pfa snf ttf dbf mdb nsf ntf wdb db fdb gdb exe dll ocx vbx sfx sys tlb awx com obj lib out o so pdb pch idb
        ncb opt
        """.split(whereSeparator: \.isWhitespace).map(String.init)
}
