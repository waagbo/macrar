// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Finds and runs RARLAB's own `rar` and `unrar`, either the copy RarInstaller fetched or one
/// the user installed. MacRAR doesn't include them.
public enum RarTools {
    public enum Status: Equatable, Sendable { case ready(URL), needsApproval(URL), missing }

    /// Where to look. Tests replace this to act as if the tools aren't installed.
    @TaskLocal static var folders = [RarInstaller.folder.path, "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
                                     NSHomeDirectory() + "/bin", NSHomeDirectory() + "/.local/bin"]

    private static func locate(_ name: String) -> [URL] {
        folders.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Whether `rar`, which creates and changes archives, can run.
    public static var creator: Status { status(of: "rar") }
    /// Whether `unrar`, which opens archives, can run.
    public static var reader: Status { status(of: "unrar") }

    /// Judges from what is already known, without starting the tool, because starting a blocked
    /// one makes macOS show a warning. `confirm` finds out for sure.
    static func status(of name: String) -> Status {
        // Prefer a copy that can run over one that's blocked.
        let found = locate(name).map(status(of:))
        return found.first { if case .ready = $0 { true } else { false } } ?? found.first ?? .missing
    }

    private static func status(of url: URL) -> Status {
        guard let data = Quarantine.value(of: url.resolvingSymlinksInPath()),
              let flags = String(data: data, encoding: .utf8)?.split(separator: ";").first,
              let bits = UInt32(flags, radix: 16) else { return .ready(url) }
        let userApproved: UInt32 = 0x40
        return bits & userApproved != 0 || hasRunBefore(url) ? .ready(url) : .needsApproval(url)
    }

    /// Starts the tool once to see whether macOS allows it. An approval given in System Settings
    /// isn't recorded on the file, so there is no other way to tell. Call this only when the
    /// user has asked for something that needs the tool.
    @discardableResult
    static func confirm(_ name: String) async -> Status {
        let known = status(of: name)
        guard case .needsApproval(let url) = known, (try? await run(url, [])) != nil else { return known }
        UserDefaults.standard.set(fingerprint(url), forKey: approvalKey(url))
        return .ready(url)
    }

    public static func confirmAll() async -> (reader: Status, creator: Status) {
        (await confirm("unrar"), await confirm("rar"))
    }

    private static func approvalKey(_ url: URL) -> String { "confirmedTool " + url.path }

    /// Changes when the tool is updated, since macOS then wants a new approval.
    private static func fingerprint(_ url: URL) -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return "" }
        return "\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec)"
    }

    private static func hasRunBefore(_ url: URL) -> Bool {
        UserDefaults.standard.string(forKey: approvalKey(url)) == fingerprint(url)
    }

    static func requireCreator() async throws -> URL {
        switch await confirm("rar") {
        case .ready(let url): return url
        case .needsApproval(let url): throw ArchiveError.rarBlocked(path: url.path)
        case .missing: throw ArchiveError.rarMissing
        }
    }

    /// Whether RARLAB's tools can be used for reading: `unrar`, or `rar` if that's all there is.
    static var canRead: Bool {
        [reader, creator].contains { if case .ready = $0 { true } else { false } }
    }

    /// Why RARLAB's tools can't be used for reading.
    static var readProblem: ArchiveError {
        for case .needsApproval(let url) in [creator, reader] { return .rarBlocked(path: url.path) }
        return .rarMissing
    }

    static func requireReader() async throws -> URL {
        if case .ready(let url) = reader { return url }
        return try await requireCreator()
    }

    /// Runs a tool to completion. The password goes through standard input, so other
    /// programs can't see it in the process list.
    static func run(_ tool: URL, _ arguments: [String], password: String? = nil, folder: URL? = nil,
                    progress: ProgressHandler? = nil) async throws -> String {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "en_US.UTF-8"
        environment["RAR"] = nil // would add the user's own default switches
        environment["RARINISWITCHES"] = nil
        process.environment = environment

        let output = Pipe(), errors = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input
        // A tool that exits early would otherwise kill the app when the password is written.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let exited = AsyncStream<Void> { stream in
                process.terminationHandler = { _ in stream.finish() }
            }
            do { try process.run() } catch {
                throw ArchiveError.failed("Couldn’t start \(tool.path): \(error.localizedDescription)")
            }
            if let password { try? input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8)) }
            try? input.fileHandleForWriting.close()

            async let errorData = drain(errors.fileHandleForReading, progress: nil)
            let outputData = await drain(output.fileHandleForReading, progress: progress)
            let errorText = String(decoding: await errorData, as: UTF8.self)
            for await _ in exited {}
            try Task.checkCancellation()

            if process.terminationReason == .uncaughtSignal {
                if process.terminationStatus == SIGKILL { throw ArchiveError.rarBlocked(path: tool.path) }
                throw ArchiveError.failed("\(tool.lastPathComponent) stopped unexpectedly.")
            }
            try check(process.terminationStatus, errorText, hasPassword: password != nil)
            return String(decoding: outputData, as: UTF8.self)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private static func drain(_ handle: FileHandle, progress: ProgressHandler?) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var all = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    all.append(chunk)
                    if let progress, let percent = lastPercent(in: chunk) { progress(Double(percent) / 100) }
                }
                continuation.resume(returning: all)
            }
        }
    }

    static func lastPercent(in chunk: Data) -> Int? {
        let text = String(decoding: chunk, as: UTF8.self)
        guard let sign = text.lastIndex(of: "%") else { return nil }
        let digits = text[..<sign].reversed().prefix { $0.isASCII && $0.isNumber }
        return Int(String(digits.reversed())).flatMap { (0...100).contains($0) ? $0 : nil }
    }

    /// Exit codes from the "Exit values" section of RAR's manual.
    private static func check(_ code: Int32, _ errors: String, hasPassword: Bool) throws {
        let detail = errors.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        // RAR also says this when it can't decrypt the header, so a password problem comes first.
        if code != 11, let missing = errors.range(of: "Cannot find volume ") {
            let part = errors[missing.upperBound...].prefix { !$0.isNewline }
            throw ArchiveError.partMissing((String(part) as NSString).lastPathComponent)
        }
        switch code {
        case 0: return
        case 3, 13: throw ArchiveError.damaged(detail)
        case 4: throw ArchiveError.locked
        case 11: throw hasPassword ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
        case 10: throw ArchiveError.failed("The archive has no matching files.")
        default:
            if errors.localizedCaseInsensitiveContains("password") {
                throw hasPassword ? ArchiveError.wrongPassword : ArchiveError.passwordRequired
            }
            throw ArchiveError.failed(detail.isEmpty ? "RAR reported error \(code)." : detail)
        }
    }
}

/// Reads the output of `unrar lt`.
enum RarListingParser {
    static func parse(_ text: String) -> (entries: [ArchiveEntry], details: [String]) {
        var entries: [ArchiveEntry] = []
        var details: [String] = []
        var fields: [String: String] = [:]
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.dateFormat = "yyyy-MM-dd HH:mm:ss"

        func flush() {
            defer { fields = [:] }
            guard let name = fields["Name"], let type = fields["Type"] else { return }
            // "Service" entries hold comments and recovery data, not files.
            guard !type.hasPrefix("Service") else { return }
            let flags = fields["Flags"] ?? ""
            let kind: ArchiveEntry.Kind = type.contains("Directory") ? .folder
                : type.localizedCaseInsensitiveContains("symbolic link") || type.contains("junction") ? .symlink : .file
            let packed = fields["Packed size"].flatMap { Int64($0) }
            // A file split over several volumes is listed once for each. The ratio is "-->" for the
            // first piece, "<->" for those in the middle and "<--" for the last, which has the checksum.
            if let last = entries.last, last.path == name, fields["Ratio"]?.hasPrefix("<") == true {
                entries[entries.count - 1].packedSize = (last.packedSize ?? 0) + (packed ?? 0)
                entries[entries.count - 1].checksum = fields["CRC32"]
                return
            }
            entries.append(ArchiveEntry(
                path: name, kind: kind,
                size: kind == .folder ? nil : fields["Size"].flatMap { Int64($0) },
                packedSize: kind == .folder ? nil : packed,
                modified: fields["mtime"].flatMap { dates.date(from: String($0.prefix(19))) },
                isEncrypted: flags.contains("encrypted"),
                checksum: fields["CRC32"]))
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let colon = line.range(of: ": ") else {
                if line.allSatisfy(\.isWhitespace) { flush() }
                continue
            }
            let key = line[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = String(line[colon.upperBound...])
            if key == "Details", details.isEmpty {
                // "volume 1" says which part this is. What matters here is that it is one.
                details = value.components(separatedBy: ", ").map { $0.hasPrefix("volume ") ? "volume" : $0 }
            } else if fields[key] == nil {
                // Names keep their spaces. Everything else is padded for display.
                fields[key] = key == "Name" ? value : value.trimmingCharacters(in: .whitespaces)
            }
        }
        flush()
        return (entries, details)
    }
}

/// Everything MacRAR does through RARLAB's tools.
enum RarBackend {
    /// -cfg- ignores the user's RAR config, -idc hides the banner, -y answers prompts.
    private static let common = ["-cfg-", "-idc", "-y"]

    static func isRar(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let signature = SelfExtractor.Kind.rar.signature
        return (try? file.read(upToCount: signature.count)) == signature || SelfExtractor.kind(of: url) == .rar
    }

    private static func passwordSwitch(_ password: String?) -> String { password == nil ? "-p-" : "-p" }

    static func list(_ url: URL, password: String?) async throws -> ArchiveListing {
        let tool = try await RarTools.requireReader()
        // -c- leaves out the comment, which could otherwise imitate listing lines.
        let text = try await RarTools.run(tool, ["lt", "-v", "-c-"] + common + [passwordSwitch(password), url.path],
                                          password: password)
        let (entries, details) = RarListingParser.parse(text)
        guard !entries.isEmpty || !details.isEmpty else { throw ArchiveError.damaged("No file list was found.") }
        let traits = details.dropFirst()
        let isFixed = traits.contains("lock") || traits.contains("volume") || traits.contains("SFX")
        return ArchiveListing(entries: entries, formatName: details.first ?? "RAR", traits: Array(traits),
                              comment: await comment(of: url, tool: tool, password: password),
                              editFormat: isFixed ? nil : .rar)
    }

    /// `unrar` can't export a comment, but prints it ahead of the "Archive:" line.
    private static func comment(of url: URL, tool: URL, password: String?) async -> String? {
        let text = try? await RarTools.run(tool, ["l"] + common + [passwordSwitch(password), url.path],
                                           password: password)
        guard let text, let end = text.range(of: "\nArchive: \(url.path)\n", options: .backwards) else { return nil }
        let head = text[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let label = "Archive comment:"
        let comment = head.hasPrefix(label) ? head.dropFirst(label.count).trimmingCharacters(in: .newlines) : head
        return comment.isEmpty ? nil : comment
    }

    static func test(_ url: URL, password: String?, progress: @escaping ProgressHandler) async throws {
        _ = try await RarTools.run(try await RarTools.requireReader(),
                                   ["t"] + common + [passwordSwitch(password), url.path],
                                   password: password, progress: progress)
    }

    static func extract(_ url: URL, password: String?, only wanted: Set<String>?, into root: URL,
                        progress: @escaping ProgressHandler) async throws {
        var arguments = ["x", "-o+"] + common + [passwordSwitch(password)]
        var list: ListFile?
        defer { list?.remove() }
        if let wanted {
            list = try ListFile(wanted.sorted())
            arguments.append("-scfl") // the list file is UTF-8
        }
        arguments.append(url.path)
        if let list { arguments.append("@" + list.url.path) }
        arguments.append(root.path + "/")
        _ = try await RarTools.run(try await RarTools.requireReader(), arguments, password: password, progress: progress)
    }

    static func create(_ request: CreateRequest, in folder: URL, progress: @escaping ProgressHandler) async throws {
        let tool = try await RarTools.requireCreator()
        var switches = ["-m\([0, 1, 3, 5][request.level.rawValue])", "-ol", "-x.DS_Store"]
        if request.isSolid { switches.append("-s") }
        if let percent = request.recoveryPercent { switches.append("-rr\(percent)p") }
        if let size = request.volumeMegabytes { switches.append("-v\(size)m") }
        if request.password != nil { switches.append(request.hidesNames ? "-hp" : "-p") }
        let output = folder.appendingPathComponent(request.destination.lastPathComponent)
        try await add(request.sources, to: output, tool: tool, switches: switches, password: request.password,
                      isSplit: request.volumeMegabytes != nil, progress: progress)
    }

    static func add(_ sources: [URL], to archive: URL, tool: URL? = nil, switches: [String] = ["-ol", "-x.DS_Store"],
                    password: String?, isSplit: Bool = false, progress: @escaping ProgressHandler) async throws {
        let rar: URL
        if let tool { rar = tool } else { rar = try await RarTools.requireCreator() }
        // Running from each item's own folder stores just its name, not its full path.
        let groups = Dictionary(grouping: sources) { $0.deletingLastPathComponent().standardizedFileURL }
            .sorted { $0.key.path < $1.key.path }
        guard groups.count == 1 || !isSplit else {
            throw ArchiveError.unsupported("To split a RAR archive, choose items that are all in the same folder.")
        }
        for (index, group) in groups.enumerated() {
            let list = try ListFile(group.value.map(\.lastPathComponent))
            defer { list.remove() }
            _ = try await RarTools.run(
                rar, ["a"] + common + ["-scfl"] + switches + [archive.path, "@" + list.url.path],
                password: password, folder: group.key,
                progress: { progress((Double(index) + $0) / Double(groups.count)) })
        }
    }

    static func maintain(_ command: [String], on archive: URL, password: String?) async throws {
        _ = try await RarTools.run(try await RarTools.requireCreator(),
                                   command + common + [passwordSwitch(password), archive.path], password: password)
    }

    /// RAR names its result "fixed.…" or "rebuilt.…". It can report an error and still save one,
    /// and saves nothing if the archive is healthy, in which case this returns nil.
    static func repair(_ url: URL, password: String?, into folder: URL,
                       progress: @escaping ProgressHandler) async throws -> URL? {
        let tool = try await RarTools.requireCreator()
        var failure: Error?
        do {
            _ = try await RarTools.run(tool, ["r"] + common + [passwordSwitch(password), url.path, folder.path + "/"],
                                       password: password, progress: progress)
        } catch is CancellationError { throw CancellationError() } catch { failure = error }
        let made = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        if let fixed = made.first(where: { $0.lastPathComponent.hasPrefix("fixed.") }) ?? made.first { return fixed }
        if let failure { throw failure }
        return nil
    }

    static func delete(_ paths: Set<String>, from archive: URL, password: String?,
                       progress: @escaping ProgressHandler) async throws {
        let list = try ListFile(paths.sorted())
        defer { list.remove() }
        _ = try await RarTools.run(try await RarTools.requireCreator(),
                                   ["d", "-scfl"] + common + [passwordSwitch(password), archive.path, "@" + list.url.path],
                                   password: password, progress: progress)
    }
}

/// File names for RAR to read, one per line, which avoids command-line length limits and
/// names that look like switches. RAR still treats * and ? in a list as wildcards.
private struct ListFile {
    let url: URL

    init(_ names: [String]) throws {
        if let bad = names.first(where: { $0.contains(where: \.isNewline) }) {
            throw ArchiveError.unsupported("RAR can’t handle the line break in the name “\(bad)”.")
        }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("MacRAR-\(UUID().uuidString).lst")
        try Data((names.joined(separator: "\n") + "\n").utf8).write(to: url, options: .withoutOverwriting)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
