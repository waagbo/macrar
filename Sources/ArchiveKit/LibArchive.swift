// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import CArchive
import Foundation

private let blockSize = 256 * 1024

/// libarchive converts file names using the C locale, so it has to be UTF-8.
private let utf8Locale: Void = { _ = setlocale(LC_CTYPE, "en_US.UTF-8") }()

private func message(_ handle: OpaquePointer) -> String {
    archive_error_string(handle).map { String(cString: $0) } ?? "Unknown error."
}

/// Reads one archive from start to end.
final class LibArchiveReader {
    private let handle: OpaquePointer
    private let hasPassword: Bool
    private let rawName: String?
    /// Set if MacRAR unpacks the outer compression itself.
    private let source: StreamSource?
    let url: URL

    /// Single-file compression, where the archive holds one unnamed stream.
    private static let rawExtensions: Set<String> = ["gz", "bz2", "xz", "zst", "lz4", "lzma", "z"]

    init(url: URL, password: String?) throws {
        _ = utf8Locale
        self.url = url
        hasPassword = password != nil

        let formats: [(OpaquePointer?) -> Int32] = [
            archive_read_support_format_zip, archive_read_support_format_7zip,
            archive_read_support_format_tar, archive_read_support_format_rar,
            archive_read_support_format_rar5, archive_read_support_format_iso9660,
            archive_read_support_format_cab, archive_read_support_format_xar,
            archive_read_support_format_cpio, archive_read_support_format_ar,
            archive_read_support_format_lha,
        ]
        let kind = StreamKind(of: url)
        let canBeRaw = Self.rawExtensions.contains(url.pathExtension.lowercased())
        let isRaw = canBeRaw && !Self.canOpen(url, kind, formats: formats)
        rawName = isRaw ? url.deletingPathExtension().lastPathComponent : nil

        let handle = archive_read_new()!
        self.handle = handle
        source = try kind.map { try StreamSource(url, $0) }
        Self.addFilters(handle)
        if isRaw { _ = archive_read_support_format_raw(handle) } else { formats.forEach { _ = $0(handle) } }
        if let password { archive_read_add_passphrase(handle, password) }
        guard Self.open(handle, url, source) == LA_OK else { throw error() }
        // Without this, anything with a name such as .gz would pass for one file that isn't compressed.
        if isRaw, source == nil, archive_filter_code(handle, 0) == 0 { throw notAnArchive }
    }

    /// Every kind of compression macOS's libarchive has built in. For the others, such as lzop, it
    /// would start whatever program of that name it finds, so they stay off.
    private static func addFilters(_ handle: OpaquePointer) {
        for add in [archive_read_support_filter_bzip2, archive_read_support_filter_compress, archive_read_support_filter_gzip,
                    archive_read_support_filter_lzip, archive_read_support_filter_lzma, archive_read_support_filter_rpm,
                    archive_read_support_filter_uu, archive_read_support_filter_xz] { _ = add(handle) }
    }

    /// `source` has to stay around as long as the handle.
    private static func open(_ handle: OpaquePointer, _ url: URL, _ source: StreamSource?) -> Int32 {
        guard let source else { return archive_read_open_filename(handle, url.path, blockSize) }
        return archive_read_open(handle, Unmanaged.passUnretained(source).toOpaque(), nil, { _, context, buffer in
            guard let piece = Unmanaged<StreamSource>.fromOpaque(context!).takeUnretainedValue().next() else { return Int(LA_FATAL) }
            buffer?.pointee = piece.baseAddress
            return piece.count
        }, nil)
    }

    deinit { archive_read_free(handle) }

    private static func canOpen(_ url: URL, _ kind: StreamKind?, formats: [(OpaquePointer?) -> Int32]) -> Bool {
        let probe = archive_read_new()!
        let source = kind.flatMap { try? StreamSource(url, $0) }
        defer { withExtendedLifetime(source) { _ = archive_read_free(probe) } }
        addFilters(probe)
        formats.forEach { _ = $0(probe) }
        var entry: OpaquePointer?
        return open(probe, url, source) == LA_OK
            && archive_read_next_header(probe, &entry) >= LA_WARN
    }

    func next() throws -> OpaquePointer? {
        var entry: OpaquePointer?
        let code = archive_read_next_header(handle, &entry)
        if code == LA_EOF { return nil }
        guard code >= LA_WARN else { throw error() }
        return entry
    }

    /// Hands the current entry's data to `body` one block at a time.
    func readData(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: blockSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            try Task.checkCancellation()
            let count = archive_read_data(handle, buffer.baseAddress, blockSize)
            if count == 0 { return }
            guard count > 0 else { throw error() }
            try body(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        }
    }

    func path(of entry: OpaquePointer) -> String {
        rawName ?? Self.string(archive_entry_pathname_utf8(entry), archive_entry_pathname(entry)) ?? ""
    }

    func symlink(of entry: OpaquePointer) -> String? {
        Self.string(archive_entry_symlink_utf8(entry), archive_entry_symlink(entry))
    }

    func hardlink(of entry: OpaquePointer) -> String? {
        Self.string(archive_entry_hardlink_utf8(entry), archive_entry_hardlink(entry))
    }

    /// Finder tags, resource forks and the like, in AppleDouble form. libarchive finds them in
    /// the helper files that macOS adds to ZIP and TAR archives.
    func macMetadata(of entry: OpaquePointer) -> Data? {
        var size = 0
        guard let bytes = archive_entry_mac_metadata(entry, &size), size > 0 else { return nil }
        return Data(bytes: bytes, count: size)
    }

    /// Falls back to the DOS code page, which old ZIP files use for names that aren't UTF-8.
    private static func string(_ utf8: UnsafePointer<CChar>?, _ raw: UnsafePointer<CChar>?) -> String? {
        if let utf8 { return String(cString: utf8) }
        guard let raw else { return nil }
        if let valid = String(validatingUTF8: raw) { return valid }
        let dos = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
        return String(data: Data(bytes: raw, count: strlen(raw)), encoding: String.Encoding(rawValue: dos))
    }

    var formatName: String {
        if rawName != nil { return url.pathExtension.uppercased() }
        let name = archive_format_name(handle).map { String(cString: $0) } ?? "Archive"
        switch family {
        case 0x30000: return editFormat?.title ?? "TAR"
        case 0x50000: return "ZIP"
        case 0xE0000: return "7z"
        case 0xD0000, 0x100000: return "RAR"
        case 0x40000: return "ISO disk image"
        default: return name
        }
    }

    private var family: Int32 { archive_format(handle) & 0xFF0000 }

    var editFormat: ArchiveFormat? {
        // A changed copy would lose any compression around the archive that MacRAR can't write.
        guard rawName == nil, source == nil else { return nil }
        switch family {
        case 0x50000: return archive_filter_code(handle, 0) == 0 ? .zip : nil
        case 0x30000:
            switch archive_filter_code(handle, 0) {
            case 0: return .tar
            case 1: return .tarGzip
            case 2: return .tarBzip2
            case 6: return .tarXz
            default: return nil
            }
        default: return nil
        }
    }

    private func error() -> Error {
        if let failure = source?.failure { return failure }
        return archiveError()
    }

    private func archiveError() -> ArchiveError {
        let text = message(handle)
        let lower = text.lowercased()
        if lower.contains("passphrase") { return hasPassword ? .wrongPassword : .passwordRequired }
        if lower.contains("encrypt") || lower.contains("crypto") {
            return .unsupported("macOS can’t decrypt this kind of archive. (\(text))")
        }
        if lower.contains("unrecognized archive format") {
            return notAnArchive
        }
        return .damaged(text)
    }

    private var notAnArchive: ArchiveError { .unsupported("“\(url.lastPathComponent)” isn’t an archive MacRAR can read.") }
}

extension mode_t {
    var isFolder: Bool { self & S_IFMT == S_IFDIR }
    var isSymlink: Bool { self & S_IFMT == S_IFLNK }
    var isRegular: Bool { self & S_IFMT == S_IFREG }
}

/// Writes one archive. The caller supplies a temporary path and moves it into place.
final class LibArchiveWriter {
    private let handle: OpaquePointer
    private let format: ArchiveFormat
    private var isClosed = false

    init(url: URL, format: ArchiveFormat, level: CompressionLevel, password: String?) throws {
        _ = utf8Locale
        self.format = format
        handle = archive_write_new()!
        var options: [String] = []
        let number = [0, 1, 6, 9][level.rawValue]
        switch format {
        case .zip:
            archive_write_set_format_zip(handle)
            options.append(level == .store ? "zip:compression=store" : "zip:compression-level=\(number)")
            if password != nil { options.append("zip:encryption=aes256") }
        case .tar, .tarGzip, .tarBzip2, .tarXz:
            archive_write_set_format_pax_restricted(handle)
            switch format {
            case .tarGzip: archive_write_add_filter_gzip(handle)
            case .tarBzip2: archive_write_add_filter_bzip2(handle)
            case .tarXz: archive_write_add_filter_xz(handle)
            default: break
            }
            // bzip2 has no level 0.
            if format != .tar { options.append("compression-level=\(format == .tarBzip2 ? max(1, number) : number)") }
        case .rar, .sevenZip:
            // These have their own backends.
            archive_write_free(handle)
            isClosed = true
            throw ArchiveError.unsupported("MacRAR can’t change this archive.")
        }
        if !options.isEmpty { try check(archive_write_set_options(handle, options.joined(separator: ","))) }
        if let password { try check(archive_write_set_passphrase(handle, password)) }
        try check(archive_write_open_filename(handle, url.path))
    }

    deinit { if !isClosed { archive_write_free(handle) } }

    struct Item {
        var path: String
        var mode: mode_t
        var size: Int64 = 0
        var modified: time_t?
        var symlink: String?
    }

    func add(_ item: Item, data: (_ write: (UnsafeRawBufferPointer) throws -> Void) throws -> Void = { _ in }) throws {
        let entry = archive_entry_new()!
        defer { archive_entry_free(entry) }
        archive_entry_set_pathname_utf8(entry, item.mode.isFolder ? item.path + "/" : item.path)
        archive_entry_set_filetype(entry, UInt32(item.mode & S_IFMT))
        archive_entry_set_perm(entry, item.mode & 0o777)
        archive_entry_set_size(entry, item.mode.isRegular ? item.size : 0)
        if let modified = item.modified { archive_entry_set_mtime(entry, modified, 0) }
        if let link = item.symlink { archive_entry_set_symlink_utf8(entry, link) }
        try check(archive_write_header(handle, entry))
        if item.mode.isRegular {
            var written: Int64 = 0
            try data { block in
                var offset = 0
                while offset < block.count {
                    let count = archive_write_data(self.handle, block.baseAddress! + offset, block.count - offset)
                    guard count > 0 else { throw ArchiveError.failed(message(self.handle)) }
                    offset += count
                }
                written += Int64(block.count)
            }
            guard written == item.size else {
                throw ArchiveError.failed("“\(item.path)” changed while it was being added. Try again.")
            }
        }
        try check(archive_write_finish_entry(handle))
    }

    func finish() throws {
        try check(archive_write_close(handle))
        archive_write_free(handle)
        isClosed = true
    }

    private func check(_ code: Int32) throws {
        guard code >= LA_WARN else { throw ArchiveError.failed(message(handle)) }
    }
}

/// Everything MacRAR does through libarchive: all formats except RAR and 7z. Streams.swift unpacks .zst and .lz4 for it.
enum LibArchiveBackend {
    static func list(_ url: URL, password: String?) throws -> ArchiveListing {
        let reader = try LibArchiveReader(url: url, password: password)
        var entries: [ArchiveEntry] = []
        while let entry = try reader.next() {
            try Task.checkCancellation()
            let raw = reader.path(of: entry)
            guard !raw.hasPrefix("__MACOSX/") else { continue }
            let path = raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            guard !path.isEmpty else { continue }
            let mode = archive_entry_filetype(entry)
            entries.append(ArchiveEntry(
                path: path,
                kind: mode.isFolder ? .folder : mode.isSymlink ? .symlink : .file,
                size: archive_entry_size_is_set(entry) != 0 && !mode.isFolder ? archive_entry_size(entry) : nil,
                modified: archive_entry_mtime_is_set(entry) != 0
                    ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(entry))) : nil,
                isEncrypted: archive_entry_is_data_encrypted(entry) > 0))
        }
        // Changing one would throw away the program in front of the archive.
        let isProgram = SelfExtractor.kind(of: url) != nil
        return ArchiveListing(entries: entries, formatName: reader.formatName, traits: isProgram ? ["SFX"] : [], comment: nil,
                              editFormat: isProgram ? nil : reader.editFormat)
    }

    static func test(_ url: URL, password: String?, progress: ProgressHandler) throws {
        let reader = try LibArchiveReader(url: url, password: password)
        let total = try list(url, password: password).totalSize
        var done: Int64 = 0
        while try reader.next() != nil {
            try reader.readData { block in
                done += Int64(block.count)
                if total > 0 { progress(min(1, Double(done) / Double(total))) }
            }
        }
    }

    /// Extracts into `root`, an empty folder nothing else is using.
    /// Returns the paths left out because they pointed outside it.
    static func extract(_ url: URL, password: String?, only wanted: Set<String>?, into root: URL,
                        totalSize: Int64, progress: ProgressHandler) throws -> [String] {
        let reader = try LibArchiveReader(url: url, password: password)
        let output = ExtractionRoot(root, only: wanted)
        var done: Int64 = 0

        while let entry = try reader.next() {
            try Task.checkCancellation()
            let raw = reader.path(of: entry)
            guard let path = output.accept(raw) else { continue }
            let type = archive_entry_filetype(entry)
            let permissions = archive_entry_perm(entry) & 0o777
            let modified = archive_entry_mtime_is_set(entry) != 0 ? archive_entry_mtime(entry) : nil
            let metadata = reader.macMetadata(of: entry)

            if type.isFolder {
                try output.addFolder(path, permissions: permissions, modified: modified, metadata: metadata)
            } else if type.isSymlink {
                output.addLink(path, to: reader.symlink(of: entry) ?? "")
            } else if let original = reader.hardlink(of: entry) {
                try output.addHardLink(path, to: original)
            } else if type.isRegular || type == 0 {
                let descriptor = try output.openFile(path)
                defer { output.closeFile(descriptor, path, permissions: permissions, modified: modified, metadata: metadata) }
                try reader.readData { block in
                    var offset = 0
                    while offset < block.count {
                        let count = write(descriptor, block.baseAddress! + offset, block.count - offset)
                        guard count > 0 else { throw ExtractionRoot.writeError(path) }
                        offset += count
                    }
                    done += Int64(block.count)
                    if totalSize > 0 { progress(min(1, Double(done) / Double(totalSize))) }
                }
            } else {
                output.skip(raw)
            }
        }
        try output.finish()
        return output.skipped
    }

    // MARK: Writing

    private static func append(_ items: [DiskItem], to writer: LibArchiveWriter, progress: (Int64) -> Void) throws {
        for disk in items {
            try Task.checkCancellation()
            try writer.add(.init(path: disk.path, mode: disk.mode, size: disk.size, modified: disk.modified, symlink: disk.symlink)) { write in
                let file = try FileHandle(forReadingFrom: disk.url)
                defer { try? file.close() }
                while let data = try file.read(upToCount: blockSize), !data.isEmpty {
                    try Task.checkCancellation()
                    try data.withUnsafeBytes { try write($0) }
                    progress(Int64(data.count))
                }
            }
        }
    }

    static func create(_ request: CreateRequest, at output: URL, progress: ProgressHandler) throws {
        let items = try DiskItem.scan(request.sources, under: "")
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let writer = try LibArchiveWriter(url: output, format: request.format, level: request.level,
                                          password: request.password)
        var done: Int64 = 0
        try append(items, to: writer) { count in
            done += count
            if total > 0 { progress(Double(done) / Double(total)) }
        }
        try writer.finish()
    }

    /// Writes a changed copy of `url` to `output`. The original is only read.
    static func rewrite(_ url: URL, to output: URL, format: ArchiveFormat, password: String?,
                        removing: Set<String>, adding sources: [URL], under prefix: String,
                        totalSize: Int64, progress: ProgressHandler) throws {
        let added = try DiskItem.scan(sources, under: prefix)
        let replaced = removing.union(added.lazy.filter { !$0.mode.isFolder }.map(\.path))
        let addedFolders = Set(added.lazy.filter { $0.mode.isFolder }.map(\.path))
        let total = totalSize + added.reduce(Int64(0)) { $0 + $1.size }
        var done: Int64 = 0
        func advance(_ count: Int64) {
            done += count
            if total > 0 { progress(min(1, Double(done) / Double(total))) }
        }

        let reader = try LibArchiveReader(url: url, password: password)
        let writer = try LibArchiveWriter(url: output, format: format, level: .normal, password: password)
        while let entry = try reader.next() {
            try Task.checkCancellation()
            let raw = reader.path(of: entry)
            let path = raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            let real = ExtractionRoot.realName(ofSidecar: path) ?? path
            if path.isEmpty || replaced.contains(real) || addedFolders.contains(path) { continue }
            guard reader.hardlink(of: entry) == nil else {
                throw ArchiveError.unsupported("This archive contains hard links, so MacRAR can’t change it safely.")
            }
            let type = archive_entry_filetype(entry)
            var item = LibArchiveWriter.Item(path: path, mode: type | (archive_entry_perm(entry) & 0o777))
            if archive_entry_mtime_is_set(entry) != 0 { item.modified = archive_entry_mtime(entry) }
            item.symlink = type.isSymlink ? reader.symlink(of: entry) : nil
            if type.isRegular {
                if archive_entry_size_is_set(entry) != 0 {
                    item.size = archive_entry_size(entry)
                } else {
                    throw ArchiveError.unsupported("This archive doesn’t record file sizes, so MacRAR can’t change it.")
                }
            }
            let metadata = reader.macMetadata(of: entry)
            // In a TAR the helper file comes before the file it describes, in a ZIP anywhere.
            if let metadata {
                let folder = (path as NSString).deletingLastPathComponent
                let helper = (folder.isEmpty ? "" : folder + "/") + "._" + (path as NSString).lastPathComponent
                try writer.add(.init(path: format == .zip ? "__MACOSX/" + helper : helper, mode: S_IFREG | 0o644,
                                     size: Int64(metadata.count), modified: item.modified)) { write in
                    try metadata.withUnsafeBytes { try write($0) }
                }
            }
            try writer.add(item) { write in
                try reader.readData { try write($0); advance(Int64($0.count)) }
            }
        }
        try append(added, to: writer, progress: advance)
        try writer.finish()
    }
}
