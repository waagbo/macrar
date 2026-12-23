// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Common
import Observation
import SwiftUI

struct JobResult {
    var summary: String
    var files: [URL] = []
    /// Whether the summary says something the user wouldn't expect.
    var isUnusual = false
}

/// One piece of work in the Activity drawer.
@MainActor @Observable
final class Job: Identifiable {
    enum State { case waiting, running, needsPassword(wasWrong: Bool), done(JobResult), failed(ArchiveError), cancelled }
    typealias Work = @MainActor (_ password: String?, _ progress: @escaping ProgressHandler) async throws -> JobResult

    let id = UUID()
    let title: String
    let symbol: String
    fileprivate(set) var state = State.waiting {
        didSet {
            guard isFinished, let end = onEnd else { return }
            onEnd = nil
            end(state)
        }
    }
    fileprivate(set) var fraction = 0.0
    @ObservationIgnored fileprivate var password: String?
    /// Whether running the work a second time makes sense. A drag, for one, is over by then.
    @ObservationIgnored fileprivate var isRepeatable = true
    /// Called once, when the job is done, has failed or was cancelled.
    @ObservationIgnored var onEnd: ((State) -> Void)?
    @ObservationIgnored fileprivate let work: Work

    init(_ title: String, symbol: String, password: String? = nil, work: @escaping Work) {
        self.title = title
        self.symbol = symbol
        self.password = password
        self.work = work
    }

    /// Whether the user has to see this: a problem, a question or an unexpected result.
    var needsReading: Bool {
        switch state {
        case .needsPassword, .failed: true
        case .done(let result): result.isUnusual
        default: false
        }
    }

    /// Whether the job stopped only because RARLAB's tools are missing or blocked.
    fileprivate var lacksRar: Bool {
        switch state { case .failed(.rarMissing), .failed(.rarBlocked): true; default: false }
    }

    var isFinished: Bool {
        switch state { case .done, .failed, .cancelled: true; default: false }
    }
}

/// Runs jobs one after another. A job that needs a password steps aside so the rest can go on.
@MainActor @Observable
final class JobCenter {
    static let shared = JobCenter()

    private(set) var jobs: [Job] = []
    /// Goes up when a job ends, so open folders know to refresh.
    private(set) var finishedCount = 0
    /// Goes up when a job needs the user, so windows know to show the drawer.
    private(set) var attentionCount = 0
    private(set) var current: Job?
    @ObservationIgnored private var task: Task<Void, Never>?

    var isRunning: Bool { current != nil }
    var overall: Double {
        let open = jobs.filter { !$0.isFinished }
        return open.isEmpty ? 1 : open.reduce(0) { $0 + $1.fraction } / Double(open.count)
    }

    @discardableResult func add(_ new: [Job]) -> [Job] {
        jobs.append(contentsOf: new)
        startNext()
        return new
    }

    func unlock(_ job: Job, with password: String) {
        job.password = password
        job.state = .waiting
        startNext()
    }

    func retry(_ job: Job) {
        job.state = .waiting
        startNext()
    }

    func cancel(_ job: Job) {
        if job === current { task?.cancel() } else if !job.isFinished { job.state = .cancelled }
    }

    /// For work done outside the queue that changed files on disk.
    func noteChange() { finishedCount += 1 }

    func clearFinished() { jobs.removeAll(where: \.isFinished) }

    private func startNext() {
        guard current == nil, let job = jobs.first(where: { if case .waiting = $0.state { true } else { false } }) else { return }
        current = job
        job.state = .running
        job.fraction = 0
        task = Task { [self] in
            do {
                let result = try await job.work(job.password) { fraction in
                    Task { @MainActor in job.fraction = fraction }
                }
                job.state = .done(result)
            } catch is CancellationError {
                job.state = .cancelled
            } catch {
                switch ArchiveError(error) {
                case .passwordRequired: job.state = .needsPassword(wasWrong: false)
                case .wrongPassword: job.state = .needsPassword(wasWrong: true)
                case let other: job.state = .failed(other)
                }
            }
            switch job.state {
            case .needsPassword, .failed: attentionCount += 1
            default: break
            }
            if !job.lacksRar { job.password = nil }
            current = nil
            finishedCount += 1
            startNext()
        }
    }
}

/// The jobs the browser can queue.
@MainActor
enum Jobs {
    @discardableResult static func unpack(_ urls: [URL], options: UnpackOptions) -> [Job] {
        if let folder = options.destination { Preferences.remember(folder) }
        return JobCenter.shared.add(urls.map { url in
            Job("Extract \(url.lastPathComponent)", symbol: Icons.extract) { password, progress in
                let archive = Archive(url: url, password: password)
                let listing = try await archive.list()
                try options.makeFolder(for: url)
                let report = try await archive.extract(listing: listing, to: options.folder(for: url), conflicts: options.conflicts,
                                                       folderPolicy: options.folders, progress: progress)
                var result = finish(report, count: countText(listing.fileCount, "file"), options)
                if options.trashes {
                    // Only throw the archive away if everything in it came out.
                    if report.skippedUnsafe.isEmpty, report.skippedExisting.isEmpty, !listing.traits.contains("volume") {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    } else { result.summary += " The archive was kept." }
                }
                return result
            }
        })
    }

    /// Unpacks part of an archive that is open. Pass nil for everything.
    static func unpack(_ paths: [String]?, of open: OpenArchive, options: UnpackOptions) {
        if let folder = options.destination { Preferences.remember(folder) }
        let what = paths.map { countText($0.count) + " from " } ?? ""
        JobCenter.shared.add([Job("Extract \(what)\(open.url.lastPathComponent)", symbol: Icons.extract,
                                  password: open.archive.password) { password, progress in
            open.remember(password)
            guard let listing = open.listing else { throw ArchiveError.failed("The archive is no longer open.") }
            try options.makeFolder(for: open.url)
            let report = try await Archive(url: open.url, password: password).extract(
                paths, listing: listing, to: options.folder(for: open.url), conflicts: options.conflicts,
                folderPolicy: options.folders, progress: progress)
            return finish(report, count: countText(paths?.count ?? listing.fileCount), options)
        }])
    }

    private static func finish(_ report: ExtractReport, count: String, _ options: UnpackOptions) -> JobResult {
        if options.reveals, !report.placed.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(report.placed) }
        var notes = ["Extracted \(count)"]
        if !report.skippedExisting.isEmpty { notes.append("kept \(report.skippedExisting.count) existing") }
        if !report.skippedUnsafe.isEmpty { notes.append("left out \(report.skippedUnsafe.count) that pointed outside the folder") }
        return JobResult(summary: notes.joined(separator: ", ") + ".", files: report.placed, isUnusual: notes.count > 1)
    }

    /// Changes an open archive, then reads it again.
    static func change(_ open: OpenArchive, _ title: String, symbol: String, done: String,
                       _ work: @escaping @MainActor (Archive, ArchiveListing, @escaping ProgressHandler) async throws -> Void) {
        JobCenter.shared.add([Job(title, symbol: symbol, password: open.archive.password) { password, progress in
            open.remember(password)
            guard let listing = open.listing else { throw ArchiveError.failed("The archive is no longer open.") }
            try await work(Archive(url: open.url, password: password), listing, progress)
            await withCheckedContinuation { continuation in open.load { continuation.resume() } }
            return JobResult(summary: done)
        }])
    }

    /// Makes copies for a drag. Runs as a job, so it can wait for a password.
    static func copies(of paths: [String], in open: OpenArchive, listing: ArchiveListing) async throws -> [URL] {
        try await withCheckedThrowingContinuation { continuation in
            let job = Job("Drag \(countText(paths.count)) from \(open.url.lastPathComponent)", symbol: "hand.draw",
                          password: open.archive.password) { password, progress in
                open.remember(password)
                let placed = try await Archive(url: open.url, password: password).extract(
                    paths, listing: listing, to: try TemporaryFolder.make(), progress: progress).placed
                return JobResult(summary: "Handed over \(countText(placed.count)).", files: placed)
            }
            job.isRepeatable = false
            job.onEnd = { state in
                switch state {
                case .done(let result): continuation.resume(returning: result.files)
                case .failed(let error): continuation.resume(throwing: error)
                default: continuation.resume(throwing: CancellationError())
                }
            }
            JobCenter.shared.add([job])
        }
    }

    /// Makes temporary copies of entries so they can be previewed or opened.
    static func withCopies(of paths: [String], in open: OpenArchive, _ body: @escaping @MainActor ([URL]) -> Void) {
        JobCenter.shared.add([Job("Open \(countText(paths.count)) from \(open.url.lastPathComponent)", symbol: "eye",
                                  password: open.archive.password) { password, progress in
            open.remember(password)
            guard let listing = open.listing else { throw ArchiveError.failed("The archive is no longer open.") }
            let report = try await Archive(url: open.url, password: password).extract(
                paths, listing: listing, to: try TemporaryFolder.make(), progress: progress)
            body(report.placed)
            return JobResult(summary: "Opened a temporary copy.")
        }])
    }

    @discardableResult static func test(_ urls: [URL], password: String? = nil) -> [Job] {
        JobCenter.shared.add(urls.map { url in
            Job("Test \(url.lastPathComponent)", symbol: "checkmark.shield", password: password) { password, progress in
                try await Archive(url: url, password: password).test(progress: progress)
                return JobResult(summary: "No errors found.")
            }
        })
    }

    static func convert(_ urls: [URL], to format: ArchiveFormat, level: CompressionLevel, newPassword: String?) {
        JobCenter.shared.add(urls.map { url in
            Job("Convert \(url.lastPathComponent) to \(format.title)", symbol: "arrow.triangle.2.circlepath") { password, progress in
                let name = ArchivePath.baseName(of: url) + "." + format.fileExtension
                let target = ArchivePath.unusedURL(for: name, in: url.deletingLastPathComponent())
                var request = CreateRequest(sources: [], destination: target, format: format)
                request.level = level
                request.password = newPassword
                let made = try await Archive(url: url, password: password).convert(request, progress: progress)
                return JobResult(summary: "Made \(made.first?.lastPathComponent ?? name).", files: made)
            }
        })
    }

    static func repair(_ urls: [URL], password: String? = nil) {
        JobCenter.shared.add(urls.map { url in
            Job("Repair \(url.lastPathComponent)", symbol: "bandage", password: password) { password, progress in
                guard let fixed = try await Archive(url: url, password: password).repair(progress: progress) else {
                    return JobResult(summary: "RAR found no damage to repair.")
                }
                return JobResult(summary: "Saved \(fixed.lastPathComponent). Test it before you rely on it.", files: [fixed])
            }
        })
    }
}

/// The drawer at the bottom of the browser.
struct ActivityDrawer: View {
    let center: JobCenter

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Activity").font(.headline)
                Spacer()
                Button("Clear Finished") { center.clearFinished() }
                    .controlSize(.small).disabled(!center.jobs.contains(where: \.isFinished))
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(center.jobs.reversed()) { job in
                        JobRow(job: job, center: center)
                        Divider().padding(.leading, 44)
                    }
                }
            }
        }
        .frame(height: 168)
        .background(.background)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct JobRow: View {
    let job: Job
    let center: JobCenter
    @State private var password = ""

    var body: some View {
        HStack(spacing: 10) {
            Icon(symbol: job.symbol).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.title).lineLimit(1).truncationMode(.middle)
                detail.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
    }

    @ViewBuilder private var detail: some View {
        switch job.state {
        case .waiting: Text("Waiting")
        case .running: ProgressView(value: job.fraction).controlSize(.small).frame(maxWidth: 260)
        case .needsPassword(let wasWrong): Text(wasWrong ? "That password didn’t work. Try again." : "This archive needs a password.")
        case .done(let result): Text(result.summary)
        case .failed(let error): Text([error.localizedDescription, error.recoverySuggestion].compactMap { $0 }.joined(separator: " "))
        case .cancelled: Text("Cancelled")
        }
    }

    @ViewBuilder private var trailing: some View {
        switch job.state {
        case .needsPassword:
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).frame(width: 150).onSubmit(unlock)
            Button("Unlock", action: unlock).disabled(password.isEmpty)
            Button("Skip") { center.cancel(job) }
        case .waiting, .running: Button("Cancel") { center.cancel(job) }.controlSize(.small)
        case .done(let result) where !result.files.isEmpty:
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(result.files) }.controlSize(.small)
        case .failed(let error):
            RarFixButton(error: error, retry: job.isRepeatable ? { center.retry(job) } : nil).controlSize(.small)
        default: EmptyView()
        }
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        center.unlock(job, with: password)
        password = ""
    }
}
