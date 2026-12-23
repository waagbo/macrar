// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A file, folder or link on disk that is about to go into an archive.
struct DiskItem {
    var url: URL
    /// Its name in the archive.
    var path: String
    var mode: mode_t
    var size: Int64 = 0
    var modified: time_t
    var symlink: String?

    /// Walks the chosen files and folders. Each keeps its own name at the top of the archive.
    static func scan(_ sources: [URL], under prefix: String) throws -> [DiskItem] {
        var found: [DiskItem] = []
        func visit(_ url: URL, _ path: String) throws {
            try Task.checkCancellation()
            guard url.lastPathComponent != ".DS_Store" else { return }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                throw ArchiveError.failed("Couldn’t read “\(url.lastPathComponent)”.")
            }
            var item = DiskItem(url: url, path: path, mode: info.st_mode, modified: info.st_mtimespec.tv_sec)
            if info.st_mode.isRegular {
                item.size = info.st_size
            } else if info.st_mode.isSymlink {
                item.symlink = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            } else if !info.st_mode.isFolder {
                return // sockets and devices
            }
            found.append(item)
            if info.st_mode.isFolder {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try visit(url.appendingPathComponent(name), path + "/" + name)
                }
            }
        }
        for source in sources {
            try visit(source, prefix.isEmpty ? source.lastPathComponent : prefix + "/" + source.lastPathComponent)
        }
        return found
    }

    /// Hands the file's contents to `body` in pieces, all in the same memory. What FileHandle reads in a loop isn't
    /// freed until the loop is over. Throws if the size isn't what it was.
    func read(_ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw readError }
        defer { close(descriptor) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 18, alignment: 16)
        defer { buffer.deallocate() }
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw readError }
            total += Int64(count)
            guard count > 0, total <= size else { break }
            try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        }
        guard total == size else { throw ArchiveError.failed("“\(path)” changed while it was being added. Try again.") }
    }

    private var readError: ArchiveError { .failed("“\(path)” couldn’t be read: \(String(cString: strerror(errno))).") }
}

/// Puts archive entries on disk without letting any of them land outside `root`, an empty folder
/// nothing else is using.
final class ExtractionRoot {
    private let root: URL
    private let wanted: Set<String>?
    /// Entries left out because they pointed outside the folder.
    private(set) var skipped: [String] = []
    // Links are made last, so no file is ever written through one.
    private var links: [(path: String, target: String)] = []
    private var folders: [(URL, mode_t, time_t?)] = []

    /// Pass `wanted` to take only those paths.
    init(_ root: URL, only wanted: Set<String>?) {
        self.root = root
        self.wanted = wanted
    }

    /// The cleaned-up path to use for an entry, or nil to leave it out.
    func accept(_ raw: String) -> String? {
        guard let path = ArchivePath.sanitize(raw) else {
            if !raw.split(separator: "/").allSatisfy({ $0 == "." }) { skipped.append(raw) }
            return nil
        }
        if let wanted, !wanted.contains(path), !wanted.contains(Self.realName(ofSidecar: path) ?? path) { return nil }
        return path
    }

    func skip(_ raw: String) { skipped.append(raw) }

    func addFolder(_ path: String, permissions: mode_t, modified: time_t?, metadata: Data? = nil) throws {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        if let metadata { apply(metadata, to: target) }
        folders.append((target, permissions, modified))
    }

    /// Creates an empty file and returns its descriptor. Hand it back to `closeFile`.
    func openFile(_ path: String) throws -> Int32 {
        let target = try makeRoom(for: path)
        let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.writeError(path) }
        return descriptor
    }

    /// Writes all of `data` to a file from `openFile`.
    static func write(_ data: UnsafeRawBufferPointer, to descriptor: Int32, _ path: String) throws {
        var offset = 0
        while offset < data.count {
            let count = Darwin.write(descriptor, data.baseAddress! + offset, data.count - offset)
            guard count > 0 else { throw writeError(path) }
            offset += count
        }
    }

    func closeFile(_ descriptor: Int32, _ path: String, permissions: mode_t, modified: time_t?, metadata: Data? = nil) {
        if let metadata { apply(metadata, to: root.appendingPathComponent(path)) }
        fchmod(descriptor, permissions == 0 ? 0o644 : permissions | S_IRUSR | S_IWUSR)
        if let modified {
            var times = [timeval(tv_sec: modified, tv_usec: 0), timeval(tv_sec: modified, tv_usec: 0)]
            futimes(descriptor, &times)
        }
        close(descriptor)
    }

    func addLink(_ path: String, to target: String) { links.append((path, target)) }

    func addHardLink(_ path: String, to original: String) throws {
        guard let source = ArchivePath.sanitize(original) else { skipped.append(path); return }
        let target = try makeRoom(for: path)
        // The original may not have been selected, in which case there is nothing to link to.
        if link(root.appendingPathComponent(source).path, target.path) != 0 { skipped.append(path) }
    }

    /// Gives `path` the same contents as `original`, a file that is already here.
    func addCopy(_ path: String, of original: String, permissions: mode_t, modified: time_t?) throws {
        let source = open(root.appendingPathComponent(original).path, O_RDONLY | O_NOFOLLOW)
        guard source >= 0 else { skipped.append(path); return }
        defer { close(source) }
        let descriptor = try openFile(path)
        defer { closeFile(descriptor, path, permissions: permissions, modified: modified) }
        guard fcopyfile(source, descriptor, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw Self.writeError(path) }
    }

    /// A path nothing uses, for something that only has to exist for a moment.
    func scratchURL() -> URL { root.appendingPathComponent(".MacRAR-\(UUID().uuidString)") }

    /// Makes the links and sets folder dates. Call this once, after everything else.
    func finish() throws {
        for (path, target) in links {
            guard ArchivePath.linkStaysInside(path: path, target: target) else { skipped.append(path); continue }
            if symlink(target, try makeRoom(for: path).path) != 0 { skipped.append(path) }
        }
        mergeSidecars()
        // Deepest first, because changing a folder's contents changes its date.
        for (folder, permissions, modified) in folders.reversed() {
            chmod(folder.path, permissions == 0 ? 0o755 : permissions | S_IRWXU)
            if let modified {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modified))], ofItemAtPath: folder.path)
            }
        }
    }

    private func makeRoom(for path: String) throws -> URL {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(target.path)
        return target
    }

    static func writeError(_ path: String) -> ArchiveError {
        .failed("Couldn’t write “\((path as NSString).lastPathComponent)”: \(String(cString: strerror(errno))).")
    }

    // MARK: Mac metadata

    /// Finder stores Mac metadata for "a/b.txt" as "__MACOSX/a/._b.txt".
    static func realName(ofSidecar path: String) -> String? {
        guard path.hasPrefix("__MACOSX/") else { return nil }
        let inner = String(path.dropFirst("__MACOSX/".count)) as NSString
        guard inner.lastPathComponent.hasPrefix("._") else { return nil }
        let name = String(inner.lastPathComponent.dropFirst(2))
        let folder = inner.deletingLastPathComponent
        return folder.isEmpty ? name : folder + "/" + name
    }

    private static let unpackFlags = copyfile_flags_t(COPYFILE_UNPACK | COPYFILE_XATTR | COPYFILE_NOFOLLOW)

    private func apply(_ metadata: Data, to target: URL) {
        let file = root.appendingPathComponent(".metadata-\(UUID().uuidString)")
        defer { unlink(file.path) }
        guard (try? metadata.write(to: file, options: .withoutOverwriting)) != nil else { return }
        copyfile(file.path, target.path, nil, Self.unpackFlags)
    }

    /// Puts metadata that arrived as separate files back on the real ones.
    private func mergeSidecars() {
        let sidecars = root.appendingPathComponent("__MACOSX")
        guard let items = FileManager.default.enumerator(atPath: sidecars.path) else { return }
        while let item = items.nextObject() as? String {
            guard let real = Self.realName(ofSidecar: "__MACOSX/" + item) else { continue }
            let target = root.appendingPathComponent(real).path
            var info = stat()
            guard lstat(target, &info) == 0, !info.st_mode.isSymlink else { continue }
            copyfile(sidecars.appendingPathComponent(item).path, target, nil, Self.unpackFlags)
        }
        try? FileManager.default.removeItem(at: sidecars)
    }
}
