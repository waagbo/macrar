// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Observation

/// One main window: where it is, on disk or inside an archive, and what is selected.
@MainActor @Observable
final class BrowserModel {
    enum Place {
        case disk(URL)
        case archive(OpenArchive, path: String)
    }

    enum Sheet: Identifiable {
        case unpackArchives([URL]), unpackEntries(OpenArchive, [String]?), convert([URL]), comment(OpenArchive)
        var id: String {
            switch self {
            case .unpackArchives: "archives"
            case .unpackEntries: "entries"
            case .convert: "convert"
            case .comment: "comment"
            }
        }
    }

    private(set) var place: Place
    private(set) var diskItems: [FileItem] = []
    private(set) var problem: String?
    private var back: [Place] = []
    private var forward: [Place] = []
    /// Details of an archive that is selected on disk but not open.
    private(set) var peek: Result<ArchiveListing, ArchiveError>?
    var selection: Set<String> = [] { didSet { if selection != oldValue { loadPeek() } } }
    var query = ""
    var sheet: Sheet?
    var showsTree = true
    var showsDetails = true
    var showsActivity = false
    var favorites = Preferences.favorites { didSet { Preferences.favorites = favorites } }

    @ObservationIgnored private var peekTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Supplied by the app delegate.
    @ObservationIgnored var pack: ([URL]) -> Void = { _ in }
    @ObservationIgnored var find: (URL) -> Void = { _ in }
    @ObservationIgnored var showPreview: ([URL]) -> Void = { _ in }

    init(folder: URL = FileManager.default.homeDirectoryForCurrentUser) { place = .disk(folder) }

    // MARK: What is shown

    var archive: OpenArchive? { if case .archive(let open, _) = place { open } else { nil } }
    var archivePath: String { if case .archive(_, let path) = place { path } else { "" } }
    var diskFolder: URL {
        switch place {
        case .disk(let url): url
        case .archive(let open, _): open.url.deletingLastPathComponent()
        }
    }

    var title: String {
        switch place {
        case .disk(let url): FileManager.default.displayName(atPath: url.path)
        case .archive(let open, _): open.url.lastPathComponent
        }
    }

    var address: String {
        switch place {
        case .disk(let url): url.path
        case .archive(let open, let path): open.url.path + (path.isEmpty ? "" : "/" + path)
        }
    }

    var items: [FileItem] {
        let all = archive.map { $0.children[archivePath] ?? [] } ?? diskItems
        return query.isEmpty ? all : all.filter { $0.name.localizedStandardContains(query) }
    }

    var selected: [FileItem] { items.filter { selection.contains($0.id) } }
    private var selectedPaths: [String] { selected.compactMap(\.entryPath) }

    /// The archives a command applies to: the open one, or those selected on disk.
    var targets: [URL] { archive.map { [$0.url] } ?? Archive.distinct(selected.filter(\.isArchive).compactMap(\.url)) }

    // MARK: What is possible

    var canGoUp: Bool { archive != nil || diskFolder.path != "/" }
    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }
    var canPack: Bool { archive == nil ? !selected.isEmpty : archive?.listing?.editFormat != nil }
    var canUnpack: Bool { archive == nil ? !targets.isEmpty : archive?.listing != nil }
    var canDelete: Bool { !selected.isEmpty && (archive == nil || archive?.listing?.editFormat != nil) }
    var canPreview: Bool { selected.contains { !$0.isFolder } }
    var canRepair: Bool { targets.contains { $0.pathExtension.lowercased() == "rar" } }
    var canMaintain: Bool { archive?.listing?.editFormat == .rar }

    // MARK: Going places

    func go(to url: URL) { move(to: .disk(url)) }

    func open(archive url: URL, showing entry: String? = nil) {
        let open = OpenArchive(url: url)
        let path = entry.map { ($0 as NSString).deletingLastPathComponent } ?? ""
        move(to: .archive(open, path: path))
        open.load { [weak self] in if let entry { self?.selection = [entry] } }
        NSDocumentController.shared.noteNewRecentDocumentURL(open.url)
    }

    /// Follows a typed path. It may lead to a folder, an archive or a folder inside an archive.
    func go(toAddress text: String) {
        let path = (text.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), path != address else { return }
        var disk = path, inner: [String] = []
        while disk != "/" {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: disk, isDirectory: &isFolder) {
                if isFolder.boolValue, inner.isEmpty { return go(to: URL(fileURLWithPath: disk)) }
                if !isFolder.boolValue {
                    let url = URL(fileURLWithPath: disk)
                    let open = archive?.url == url ? archive! : OpenArchive(url: url)
                    move(to: .archive(open, path: inner.joined(separator: "/")))
                    if open.listing == nil { open.load() }
                    return
                }
                break
            }
            inner.insert((disk as NSString).lastPathComponent, at: 0)
            disk = (disk as NSString).deletingLastPathComponent
        }
        NSSound.beep()
    }

    func goBack() { if let last = back.popLast() { forward.append(place); show(last) } }
    func goForward() { if let next = forward.popLast() { back.append(place); show(next) } }

    func goUp() {
        guard canGoUp else { return }
        switch place {
        case .disk(let url):
            move(to: .disk(url.deletingLastPathComponent()))
            selection = [url.path]
        case .archive(let open, let path) where path.isEmpty:
            move(to: .disk(open.url.deletingLastPathComponent()))
            selection = [open.url.path]
        case .archive(let open, let path):
            move(to: .archive(open, path: (path as NSString).deletingLastPathComponent))
            selection = [path]
        }
    }

    private func move(to next: Place) {
        back.append(place)
        forward = []
        show(next)
    }

    private func show(_ next: Place) {
        let old = diskFolder
        place = next
        selection = []
        query = ""
        if case .disk(let url) = next {
            if url != old { diskItems = [] }
            reload()
        }
    }

    func reload() {
        guard case .disk(let folder) = place else { return }
        let showsHidden = UserDefaults.standard.bool(forKey: Preferences.Key.hidden)
        loadTask?.cancel()
        loadTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(FileItem.keys),
                                                                options: showsHidden ? [] : [.skipsHiddenFiles])
                        .map { FileItem(disk: $0, in: folder) }
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let found):
                diskItems = found
                problem = nil
                let known = Set(found.map(\.id))
                if !selection.isSubset(of: known) { selection.formIntersection(known) }
            case .failure(let error):
                diskItems = []
                problem = error.localizedDescription
            }
        }
    }

    // MARK: Commands

    func open(_ item: FileItem) {
        switch item.source {
        case .parent: goUp()
        case .disk(let url):
            if item.isFolder { go(to: url) }
            // Self-extracting archives look like ordinary Windows programs, so check inside.
            else if item.isArchive || Archive.looksLikeArchive(url) { open(archive: url) }
            else { NSWorkspace.shared.open(url) }
        case .entry(let path):
            guard let archive else { return }
            if item.isFolder { move(to: .archive(archive, path: path)) }
            else { Jobs.withCopies(of: [path], in: archive) { $0.forEach { NSWorkspace.shared.open($0) } } }
        }
    }

    func packCommand() {
        if archive != nil {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.prompt = "Add"
            panel.message = "Choose files or folders to add to “\(title)”."
            if panel.runModal() == .OK { add(panel.urls) }
        } else {
            pack(selected.compactMap(\.url))
        }
    }

    /// Files dropped on the list go into the open archive, or into a new one.
    func receive(_ urls: [URL]) {
        if archive != nil { add(urls) }
        else if urls.count == 1, Archive.looksLikeArchive(urls[0]) { open(archive: urls[0]) }
        else { pack(urls) }
    }

    private func add(_ urls: [URL]) {
        guard let archive, let listing = archive.listing, !urls.isEmpty else { return }
        // RAR's tool can only add at the top level.
        let folder = listing.editFormat == .rar ? "" : archivePath
        let existing = Set(listing.entries.map(\.path))
        let clashes = urls.map(\.lastPathComponent).filter { existing.contains(folder.isEmpty ? $0 : folder + "/" + $0) }
        if let first = clashes.first {
            guard confirm(clashes.count == 1 ? "Replace “\(first)” in this archive?" : "Replace \(countText(clashes.count)) in this archive?",
                          "The archive already has items with the same names. Files inside folders are merged.",
                          button: "Replace") else { return }
        }
        Jobs.change(archive, "Add \(countText(urls.count)) to \(title)", symbol: "plus.square", done: "Added \(countText(urls.count)).") {
            try await $0.add(urls, into: folder, listing: $1, progress: $2)
        }
    }

    func unpackCommand() {
        if let archive {
            if archive.listing != nil { sheet = .unpackEntries(archive, selectedPaths.isEmpty ? nil : selectedPaths) }
        } else if !targets.isEmpty { sheet = .unpackArchives(targets) }
    }

    func testCommand() {
        guard !targets.isEmpty else { return }
        showsActivity = true
        Jobs.test(targets, password: archive?.archive.password)
    }

    func previewCommand() {
        let files = selected.filter { !$0.isFolder }
        guard !files.isEmpty else { return }
        if let archive { Jobs.withCopies(of: files.compactMap(\.entryPath), in: archive) { [weak self] in self?.showPreview($0) } }
        else { showPreview(files.compactMap(\.url)) }
    }

    func deleteCommand() {
        guard canDelete else { return }
        guard let archive else {
            NSWorkspace.shared.recycle(selected.compactMap(\.url)) { [weak self] _, error in
                Task { @MainActor in
                    if let error { NSApp.presentError(error) }
                    self?.reload()
                }
            }
            return
        }
        let paths = selectedPaths
        guard confirm("Delete \(paths.count == 1 ? "“\(selected[0].name)”" : countText(paths.count)) from this archive?",
                      "You can’t undo this.", button: "Delete", isDestructive: true) else { return }
        Jobs.change(archive, "Delete \(countText(paths.count)) from \(title)", symbol: "trash", done: "Deleted \(countText(paths.count)).") {
            try await $0.delete(paths, listing: $1, progress: $2)
        }
    }

    func findCommand() { find(diskFolder) }
    func convertCommand() { if !targets.isEmpty { sheet = .convert(targets) } }

    func repairCommand() {
        let rars = targets.filter { $0.pathExtension.lowercased() == "rar" }
        guard !rars.isEmpty else { return }
        showsActivity = true
        Jobs.repair(rars, password: archive?.archive.password)
    }

    func lockCommand() {
        guard let archive, canMaintain,
              confirm("Lock “\(title)” for good?", "Nobody will be able to add, delete or change files in it. RAR has no way to unlock it.",
                      button: "Lock") else { return }
        Jobs.change(archive, "Lock \(title)", symbol: "lock", done: "Locked.") { archive, listing, _ in try await archive.lock(listing: listing) }
    }

    func recoveryCommand() {
        guard let archive, canMaintain else { return }
        Jobs.change(archive, "Add recovery data to \(title)", symbol: "cross.case", done: "Added 5% recovery data.") { archive, listing, _ in
            try await archive.addRecoveryData(percent: 5, listing: listing)
        }
    }

    func commentCommand() { if let archive, canMaintain { sheet = .comment(archive) } }

    func newFolder() {
        guard archive == nil else { return }
        do {
            let url = ArchivePath.unusedURL(for: "New Folder", in: diskFolder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            reload()
        } catch { NSApp.presentError(error) }
    }

    func revealInFinder() {
        let urls = archive.map { [$0.url] } ?? selected.compactMap(\.url)
        NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [diskFolder] : urls)
    }

    func toggleFavorite() {
        if let index = favorites.firstIndex(where: { $0.path == diskFolder.path }) { favorites.remove(at: index) }
        else { favorites.append(diskFolder) }
    }

    private func confirm(_ question: String, _ detail: String, button: String, isDestructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = detail
        alert.addButton(withTitle: button).hasDestructiveAction = isDestructive
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Reads a selected archive for the details pane, after a pause so arrowing through a list stays quick.
    func loadPeek() {
        peekTask?.cancel()
        peek = nil
        guard archive == nil, showsDetails, selection.count == 1, let url = targets.first else { return }
        peekTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let result: Result<ArchiveListing, ArchiveError>
            do { result = .success(try await Archive(url: url).list()) } catch { result = .failure(ArchiveError(error)) }
            if !Task.isCancelled { peek = result }
        }
    }
}
