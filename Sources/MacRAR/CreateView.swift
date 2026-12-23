// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Observation
import SwiftUI

@MainActor @Observable
final class CreateModel {
    var sources: [URL]
    var format = Preferences.format
    var level = Preferences.level
    var password = ""
    var hidesNames = false
    var isSolid = false
    var addsRecovery = false
    var splits = false
    var volumeMegabytes = 100
    private(set) var fraction: Double?
    var error: ArchiveError?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var close: () -> Void = {}

    init(sources: [URL]) { self.sources = sources }

    var rarProblem: ArchiveError? {
        guard format == .rar else { return nil }
        switch RarStatus.shared.tool {
        case .ready: return nil
        case .needsApproval(let url): return .rarBlocked(path: url.path)
        case .missing: return .rarMissing
        }
    }

    var canCreate: Bool { !sources.isEmpty && fraction == nil && rarProblem == nil }

    func add(_ urls: [URL]) { sources += urls.filter { !sources.contains($0) } }

    func chooseDestinationAndCreate() {
        let panel = NSSavePanel()
        let base = sources.count == 1 ? ArchivePath.splitName(sources[0].lastPathComponent).stem : "Archive"
        panel.nameFieldStringValue = base + "." + format.fileExtension
        panel.directoryURL = sources[0].deletingLastPathComponent()
        panel.prompt = "Create"
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if !url.lastPathComponent.lowercased().hasSuffix("." + format.fileExtension) {
            url = ArchivePath.unusedURL(for: url.lastPathComponent + "." + format.fileExtension,
                                        in: url.deletingLastPathComponent())
        }

        var request = CreateRequest(sources: sources, destination: url, format: format)
        request.level = level
        if format.supportsPassword, !password.isEmpty { request.password = password }
        if format.canHideNames { request.hidesNames = hidesNames && request.password != nil }
        if format.canSplit { request.volumeMegabytes = splits ? max(1, volumeMegabytes) : nil }
        if format == .rar {
            request.isSolid = isSolid
            request.recoveryPercent = addsRecovery ? 5 : nil
        }
        fraction = 0
        task = Task { [self] in
            do {
                let made = try await Archive.create(request) { [weak self] value in
                    Task { @MainActor in if self?.fraction != nil { self?.fraction = value } }
                }
                NSWorkspace.shared.activateFileViewerSelecting(made)
                fraction = nil
                JobCenter.shared.noteChange()
                close()
            } catch {
                fraction = nil
                if !(error is CancellationError) { self.error = ArchiveError(error) }
            }
        }
    }

    func cancel() { task?.cancel() }
}

struct CreateView: View {
    @Bindable var model: CreateModel

    private static func choose() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose files or folders to pack."
        return panel.runModal() == .OK ? panel.urls : []
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(model.sources, id: \.self) { url in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                            Spacer()
                            Button { model.sources.removeAll { $0 == url } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.tertiary)
                                .accessibilityLabel("Remove \(url.lastPathComponent)")
                        }
                    }
                    if model.sources.isEmpty {
                        Text("Drop files or folders here, or choose them.").foregroundStyle(.secondary)
                    }
                    Button("Choose Files…") { model.add(Self.choose()) }
                } header: { Text("What to pack") }

                Section("Format") {
                    Picker("Format", selection: $model.format) {
                        ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) }
                    }
                    if let note = model.format.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                    if model.format.supportsLevel {
                        Picker("Compression", selection: $model.level) {
                            ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    if let problem = model.rarProblem {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(problem.localizedDescription, systemImage: "exclamationmark.triangle").font(.headline)
                            Text(problem.recoverySuggestion ?? "").font(.callout).foregroundStyle(.secondary)
                            HStack {
                                Button("Check Again") { Task { await RarStatus.shared.confirm() } }
                                RarFixButton(error: problem)
                            }
                        }
                    }
                }

                if model.format.supportsPassword {
                    Section("Password") {
                        SecureField("Password", text: $model.password, prompt: Text("Optional"))
                        if model.format.canHideNames {
                            Toggle("Hide file names too", isOn: $model.hidesNames).disabled(model.password.isEmpty)
                        }
                    }
                }
                if model.format == .rar {
                    Section("RAR options") {
                        Toggle("Solid (smaller, but slower to open single files)", isOn: $model.isSolid)
                        Toggle("Add 5% recovery data to repair damage", isOn: $model.addsRecovery)
                    }
                }
                if model.format.canSplit {
                    Section("Parts") {
                        Toggle("Split into parts", isOn: $model.splits)
                        if model.splits {
                            TextField("Size of each part (MB)", value: $model.volumeMegabytes, format: .number)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(model.fraction != nil)

            Divider()
            HStack {
                if let fraction = model.fraction {
                    ProgressView(value: fraction)
                    Button("Cancel") { model.cancel() }
                } else {
                    Spacer()
                    Button("Create…") { model.chooseDestinationAndCreate() }
                        .keyboardShortcut(.defaultAction).disabled(!model.canCreate)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 440, minHeight: 440)
        .dropDestination(for: URL.self) { urls, _ in
            model.add(urls.filter(\.isFileURL))
            return true
        }
        .alert(model.error?.localizedDescription ?? "", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
            if let error = model.error { RarFixButton(error: error) }
        } message: { Text(model.error?.recoverySuggestion ?? "") }
    }
}
