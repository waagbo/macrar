// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Fetches RARLAB's own package of `rar` and `unrar`, straight from rarlab.com and unchanged.
/// The licence lets nobody else hand it out inside another program, so MacRAR doesn't include it.
public enum RarInstaller {
    public static let page = URL(string: "https://www.rarlab.com/download.htm")!

    public struct Package: Equatable, Sendable {
        public var version: String
        public var url: URL
    }

    /// A package that has been downloaded and unpacked but not installed.
    public struct Download: Sendable {
        public var version: String
        public var licence: String
        fileprivate var staging: Staging
        fileprivate var contents: URL

        public func discard() { staging.remove() }
    }

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacRAR/RAR", isDirectory: true)

    #if arch(arm64)
    private static let machine = "arm64"
    #else
    private static let machine = "x64"
    #endif

    /// Finds the newest package for this kind of Mac on RARLAB's download page.
    public static func findPackage() async throws -> Package {
        let data = try await fetch(page, limit: 2 << 20)
        guard let package = package(in: String(decoding: data, as: UTF8.self), machine: machine) else {
            throw ArchiveError.failed("RARLAB’s download page doesn’t list RAR for this kind of Mac.")
        }
        return package
    }

    static func package(in html: String, machine: String) -> Package? {
        let pattern = #/rarmacos-(arm64|arm|x64)-(\d{3,4})\.tar\.gz/#
        let names = [machine] + (machine == "arm64" ? ["arm"] : [])
        let newest = html.matches(of: pattern).filter { names.contains(String($0.1)) }.max { Int($0.2)! < Int($1.2)! }
        guard let newest else { return nil }
        // Only the file name comes from the page. The address is always RARLAB's.
        return Package(version: "\(newest.2.dropLast(2)).\(newest.2.suffix(2))",
                       url: URL(string: "https://www.rarlab.com/rar/\(newest.0)")!)
    }

    public static func download(_ package: Package) async throws -> Download {
        try unpack(try await fetch(package.url, limit: 32 << 20), version: package.version)
    }

    static func unpack(_ data: Data, version: String) throws -> Download {
        let staging = try Staging(near: nil)
        do {
            let file = staging.url.appendingPathComponent("rar.tar.gz")
            try data.write(to: file)
            let root = staging.url.appendingPathComponent("files", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            _ = try LibArchiveBackend.extract(file, password: nil, only: nil, into: root, totalSize: 0, progress: { _ in })
            let contents = root.appendingPathComponent("rar", isDirectory: true)
            guard isProgram(contents.appendingPathComponent("rar")), isProgram(contents.appendingPathComponent("unrar")),
                  let licence = try? Data(contentsOf: contents.appendingPathComponent("license.txt")) else {
                throw ArchiveError.failed("The download isn’t the RAR package MacRAR expected, so nothing was installed.")
            }
            return Download(version: version, licence: String(decoding: licence, as: UTF8.self), staging: staging, contents: contents)
        } catch {
            staging.remove()
            throw error
        }
    }

    private static func isProgram(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode.isRegular, info.st_mode & S_IXUSR != 0,
              let file = try? FileHandle(forReadingFrom: url), let magic = try? file.read(upToCount: 4) else { return false }
        return magic == Data([0xCF, 0xFA, 0xED, 0xFE]) || magic == Data([0xCA, 0xFE, 0xBA, 0xBE])
    }

    /// Puts the whole package in the user's Library. Call this after the user has accepted the licence.
    /// The tools carry the usual "downloaded" mark: they have no developer signature that MacRAR
    /// could check, so whether to trust them is left to macOS and the user.
    public static func install(_ download: Download) throws { try install(download, in: folder) }

    static func install(_ download: Download, in folder: URL) throws {
        defer { download.discard() }
        let mark = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));MacRAR;\(UUID().uuidString)"
        Quarantine.apply(Data(mark.utf8), toTree: download.contents)
        let files = FileManager.default
        try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: folder.path) {
            _ = try files.replaceItemAt(folder, withItemAt: download.contents)
        } else {
            try files.moveItem(at: download.contents, to: folder)
        }
    }

    private static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: StayOnSite(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(from: url) } catch is CancellationError { throw CancellationError() } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw ArchiveError.failed("Couldn’t reach rarlab.com: \(error.localizedDescription)")
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= limit else {
            throw ArchiveError.failed("rarlab.com didn’t send the file MacRAR asked for.")
        }
        return data
    }
}

/// Refuses redirects that leave RARLAB's site or its secure connection.
private final class StayOnSite: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard request.url?.scheme == "https", let host = request.url?.host(),
              host == "rarlab.com" || host.hasSuffix(".rarlab.com") else { return nil }
        return request
    }
}
