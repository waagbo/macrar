// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import FinderSync
import SwiftUI

enum DestinationChoice: String, CaseIterable, Identifiable {
    case besideArchive, downloads, lastUsed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .besideArchive: "Next to the archive"
        case .downloads: "Downloads"
        case .lastUsed: "The last folder I used"
        }
    }
}

/// Settings, stored in the app's defaults. Views bind to the same keys with @AppStorage.
enum Preferences {
    enum Key {
        static let destination = "unpackDestination", conflicts = "unpackConflicts", folders = "unpackFolders"
        static let reveal = "unpackReveal", trash = "unpackTrash", lastFolder = "unpackLastFolder"
        static let format = "packFormat", level = "packLevel"
        static let hidden = "showHiddenFiles", favorites = "favoriteFolders"
    }

    private static var store: UserDefaults { .standard }

    static func registerDefaults() { store.register(defaults: [Key.reveal: true, Key.level: CompressionLevel.normal.rawValue]) }

    static var conflicts: ConflictPolicy { store.string(forKey: Key.conflicts).flatMap(ConflictPolicy.init) ?? .keepBoth }
    static var folders: FolderPolicy { store.string(forKey: Key.folders).flatMap(FolderPolicy.init) ?? .whenNeeded }
    static var format: ArchiveFormat { store.string(forKey: Key.format).flatMap(ArchiveFormat.init) ?? .zip }
    static var level: CompressionLevel { CompressionLevel(rawValue: store.integer(forKey: Key.level)) ?? .normal }

    static var favorites: [URL] {
        get { (store.stringArray(forKey: Key.favorites) ?? []).map { URL(fileURLWithPath: $0) } }
        set { store.set(newValue.map(\.path), forKey: Key.favorites) }
    }

    /// Where unpacking goes unless the user picks somewhere else. Nil means next to each archive.
    static var destination: URL? {
        switch store.string(forKey: Key.destination).flatMap(DestinationChoice.init) ?? .besideArchive {
        case .besideArchive: return nil
        case .downloads: return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        case .lastUsed:
            guard let path = store.string(forKey: Key.lastFolder), FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
    }

    static func remember(_ folder: URL) { store.set(folder.path, forKey: Key.lastFolder) }
}

struct UnpackOptions {
    /// Nil puts each archive's files next to that archive.
    var destination: URL? = Preferences.destination
    var conflicts = Preferences.conflicts
    var folders = Preferences.folders
    var reveals = UserDefaults.standard.bool(forKey: Preferences.Key.reveal)
    var trashes = UserDefaults.standard.bool(forKey: Preferences.Key.trash)

    func folder(for archive: URL) -> URL { destination ?? archive.deletingLastPathComponent() }

    /// A typed destination may not exist yet.
    func makeFolder(for archive: URL) throws {
        try FileManager.default.createDirectory(at: folder(for: archive), withIntermediateDirectories: true)
    }
}

struct SettingsView: View {
    @AppStorage(Preferences.Key.destination) private var destination = DestinationChoice.besideArchive
    @AppStorage(Preferences.Key.conflicts) private var conflicts = ConflictPolicy.keepBoth
    @AppStorage(Preferences.Key.folders) private var folders = FolderPolicy.whenNeeded
    @AppStorage(Preferences.Key.reveal) private var reveals = true
    @AppStorage(Preferences.Key.trash) private var trashes = false
    @AppStorage(Preferences.Key.format) private var format = ArchiveFormat.zip
    @AppStorage(Preferences.Key.level) private var level = CompressionLevel.normal
    @AppStorage(Preferences.Key.hidden) private var showsHidden = false
    @State private var finderMenuIsOn = false
    let installRar: () -> Void

    var body: some View {
        Form {
            Section("Extracting") {
                Picker("Put files", selection: $destination) { ForEach(DestinationChoice.allCases) { Text($0.title).tag($0) } }
                Picker("If a name is taken", selection: $conflicts) { ForEach(ConflictPolicy.allCases) { Text($0.title).tag($0) } }
                Picker("Make a folder for each archive", selection: $folders) { ForEach(FolderPolicy.allCases) { Text($0.title).tag($0) } }
                Toggle("Show the files in Finder afterwards", isOn: $reveals)
                Toggle("Move the archive to the Trash afterwards", isOn: $trashes)
            }
            Section("Packing") {
                Picker("Usual format", selection: $format) { ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) } }
                Picker("Usual compression", selection: $level) { ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) } }
            }
            Section("Browser") { Toggle("Show hidden files", isOn: $showsHidden) }
            Section {
                toolRow("unrar", "Opens RAR archives", RarStatus.shared.reader)
                toolRow("rar", "Creates and changes RAR archives", RarStatus.shared.creator)
                HStack {
                    Button("Check Again") { Task { await RarStatus.shared.confirm() } }
                    Button(RarStatus.shared.creator == .missing ? "Install…" : "Get Newest Version…", action: installRar)
                }
            } header: { Text("RAR tools") } footer: {
                Text("These come from RARLAB and have their own licence. MacRAR runs them but doesn’t include them.")
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
            Section {
                LabeledContent("Extract commands in the right-click menu") {
                    Text(finderMenuIsOn ? "On" : "Off").foregroundStyle(.secondary)
                    Button(finderMenuIsOn ? "Change…" : "Turn On…") { FIFinderSyncController.showExtensionManagementInterface() }
                }
            } header: { Text("Finder") } footer: {
                Text("System Settings lists MacRAR under Login Items & Extensions, in the Finder group.")
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 600)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { finderMenuIsOn = await FinderMenu.isOn() }
        }
        .task { finderMenuIsOn = await FinderMenu.isOn() }
    }

    private func toolRow(_ name: String, _ purpose: String, _ status: RarTools.Status) -> some View {
        LabeledContent {
            switch status {
            case .ready: Label("Ready", systemImage: "checkmark.circle")
            case .needsApproval: Label("Blocked by macOS", systemImage: "hand.raised")
            case .missing: Label("Not installed", systemImage: "xmark.circle").foregroundStyle(.secondary)
            }
        } label: {
            Text(name).monospaced()
            Text(purpose)
        }
    }
}
