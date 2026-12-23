// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import SwiftUI

/// Asks where to extract and how. Used as a sheet in the browser and as a window from Finder.
struct ExtractSheet: View {
    let archives: [URL]
    /// What is being extracted, if not whole archives.
    var items: String?
    let close: () -> Void
    let start: (UnpackOptions) -> Void
    @State private var options = UnpackOptions()
    @State private var path: String

    init(archives: [URL], items: String? = nil, close: @escaping () -> Void, start: @escaping (UnpackOptions) -> Void) {
        self.archives = archives
        self.items = items
        self.close = close
        self.start = start
        // Several archives in different folders can each be extracted next to themselves.
        let folders = Set(archives.map { UnpackOptions().folder(for: $0) })
        _path = State(initialValue: folders.count == 1 ? (folders.first!.path as NSString).abbreviatingWithTildeInPath : "")
    }

    private var offersTrash: Bool { items == nil }
    var size: NSSize { NSSize(width: 540, height: offersTrash ? 400 : 360) }
    private var title: String { items ?? (archives.count == 1 ? "“\(archives[0].lastPathComponent)”" : countText(archives.count, "archive")) }
    /// The typed folder, or nil for "next to each archive".
    private var folder: URL? {
        let text = path.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : URL(fileURLWithPath: (text as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }
    private var problem: String? {
        guard let folder else { return archives.count == 1 ? "Type or choose a folder." : nil }
        let text = path.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("/") || text.hasPrefix("~") else { return "Start the path with / or ~." }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && !isFolder.boolValue ? "That’s a file, not a folder." : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Extract \(title)") {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("To")
                            TextField("To", text: $path, prompt: Text("Next to each archive")).labelsHidden().textFieldStyle(.roundedBorder)
                            Button("Choose…", action: choose)
                        }
                        Text(problem ?? note).font(.caption).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    }
                    Picker("Duplicate file names", selection: $options.conflicts) { ForEach(ConflictPolicy.allCases) { Text($0.title).tag($0) } }
                    Picker("Make a folder for each archive", selection: $options.folders) { ForEach(FolderPolicy.allCases) { Text($0.title).tag($0) } }
                }
                Section("After extraction") {
                    Toggle("Show the files in *Finder*", isOn: $options.reveals)
                    if offersTrash { Toggle("Move the archive to the *Trash*", isOn: $options.trashes) }
                }
            }
            .formStyle(.grouped)
            SheetButtons(action: "Extract", isDisabled: problem != nil, close: close) {
                options.destination = folder
                start(options)
                close()
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var note: String {
        guard let folder else { return "Each archive is extracted into the folder it’s in." }
        return FileManager.default.fileExists(atPath: folder.path) ? " " : "This folder will be created."
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder ?? archives[0].deletingLastPathComponent()
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { path = (url.path as NSString).abbreviatingWithTildeInPath }
    }
}

struct ConvertSheet: View {
    let urls: [URL]
    let onStart: () -> Void
    @State private var format = Preferences.format
    @State private var level = Preferences.level
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("New format", selection: $format) { ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) } }
                    if let note = format.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                    if format.supportsLevel {
                        Picker("Compression", selection: $level) { ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) } }
                    }
                    if format.supportsPassword { SecureField("Password for the copy", text: $password, prompt: Text("Optional")) }
                } header: {
                    Text("Convert \(countText(urls.count, "archive"))")
                } footer: {
                    Text(format.supportsPassword ? "The new copy goes next to the original, which stays as it is. A password on the original isn’t carried over."
                         : "The new copy goes next to the original, which stays as it is. \(format.title) copies aren’t encrypted.")
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            SheetButtons(action: "Convert", close: { dismiss() }) {
                let secret = format.supportsPassword && !password.isEmpty ? password : nil
                Jobs.convert(urls, to: format, level: level, newPassword: secret)
                onStart()
                dismiss()
            }
        }
        .frame(width: 480, height: 270)
    }
}

struct CommentSheet: View {
    let open: OpenArchive
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(open: OpenArchive) {
        self.open = open
        _text = State(initialValue: open.listing?.comment ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Comment for “\(open.url.lastPathComponent)”").font(.headline).padding(16)
            TextEditor(text: $text).font(.body).border(.separator).padding(.horizontal, 16)
            SheetButtons(action: "Save", close: { dismiss() }) {
                Jobs.change(open, "Save comment in \(open.url.lastPathComponent)", symbol: "text.bubble", done: "Saved the comment.") {
                    [text] archive, listing, _ in try await archive.setComment(text, listing: listing)
                }
                dismiss()
            }
        }
        .frame(width: 460, height: 320)
    }
}

private struct SheetButtons: View {
    let action: String
    var isDisabled = false
    let close: () -> Void
    let run: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            Button(action, action: run).keyboardShortcut(.defaultAction).disabled(isDisabled)
        }
        .padding(16)
    }
}

/// Shown in place of the list when an archive hides its file names.
struct UnlockView: View {
    let name: String
    let wasWrong: Bool
    let unlock: (String) -> Void
    @State private var password = ""

    var body: some View {
        ContentUnavailableView {
            Label("“\(name)” is locked", systemImage: "lock")
        } description: {
            Text(wasWrong ? "That password didn’t work. Check it and try again."
                 : "Its file names are encrypted, so you need the password to see what’s inside.")
        } actions: {
            HStack {
                SecureField("Password", text: $password).textFieldStyle(.roundedBorder).frame(width: 200).onSubmit(submit)
                Button("Unlock", action: submit).disabled(password.isEmpty)
            }
        }
    }

    private func submit() { if !password.isEmpty { unlock(password) } }
}

@MainActor @Observable
final class SearchModel {
    var folder: URL
    var query = ""
    var insideArchives = true
    private(set) var hits: [SearchHit] = []
    private(set) var status = "Use * and ? to match a whole name, such as *.pdf."
    private(set) var isSearching = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(folder: URL) { self.folder = folder }

    func start() {
        task?.cancel()
        hits = []
        isSearching = true
        status = "Searching…"
        let (stream, feed) = AsyncStream.makeStream(of: SearchHit.self)
        let (folder, query, inside) = (folder, query, insideArchives)
        task = Task {
            let worker = Task.detached {
                defer { feed.finish() }
                return try await ArchiveSearch.run(in: folder, query: query, insideArchives: inside) { feed.yield($0) }
            }
            await withTaskCancellationHandler {
                for await hit in stream { hits.append(hit) }
            } onCancel: { worker.cancel() }
            let summary = try? await worker.value
            guard !Task.isCancelled else { return }
            isSearching = false
            var text = "Found \(countText(hits.count))."
            if let summary, inside { text += " Looked inside \(countText(summary.archivesRead, "archive"))." }
            if let missed = summary?.unreadable.count, missed > 0 { text += " Couldn’t read \(countText(missed, "archive"))." }
            status = text
        }
    }

    func stop() {
        task?.cancel()
        isSearching = false
        status = "Stopped. Found \(countText(hits.count)) so far."
    }
}

struct SearchView: View {
    @Bindable var model: SearchModel
    let show: (SearchHit) -> Void
    @State private var selection: SearchHit.ID?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $model.query, prompt: Text("Part of a file name")).onSubmit(model.start)
                LabeledContent("In") {
                    HStack {
                        Text(model.folder.path).lineLimit(1).truncationMode(.head)
                        Button("Choose…", action: choose)
                    }
                }
                Toggle("Look inside archives", isOn: $model.insideArchives)
            }
            .formStyle(.grouped).scrollDisabled(true).frame(height: 158)
            Table(model.hits, selection: $selection) {
                TableColumn("Name") { hit in Label(hit.name, systemImage: hit.entryPath == nil ? "doc" : "shippingbox") }
                TableColumn("Where") { hit in
                    Text(hit.entryPath == nil ? hit.url.deletingLastPathComponent().path : hit.url.path).truncationMode(.head).foregroundStyle(.secondary)
                }
                TableColumn("Size") { hit in Text(hit.size.map(byteText) ?? "").monospacedDigit() }.width(80)
            }
            .contextMenu(forSelectionType: SearchHit.ID.self) { ids in
                Button("Show in MacRAR") { reveal(ids) }
            } primaryAction: { reveal($0) }
            Divider()
            HStack {
                if model.isSearching { ProgressView().controlSize(.small) }
                Text(model.status).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Show") { selection.map { reveal([$0]) } }.disabled(selection == nil)
                if model.isSearching { Button("Stop", action: model.stop) } else {
                    Button("Search", action: model.start).keyboardShortcut(.defaultAction).disabled(model.query.isEmpty)
                }
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    private func reveal(_ ids: Set<SearchHit.ID>) { model.hits.first { ids.contains($0.id) }.map(show) }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = model.folder
        if panel.runModal() == .OK, let url = panel.url { model.folder = url }
    }
}
