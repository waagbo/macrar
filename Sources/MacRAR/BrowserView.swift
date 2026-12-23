// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import ArchiveKit
import Common
import SwiftUI

/// The main window: button bar, address bar, folders, list, details and status bar.
struct BrowserView: View {
    @Bindable var model: BrowserModel
    private let center = JobCenter.shared

    var body: some View {
        VStack(spacing: 0) {
            CommandBar(model: model)
            Divider()
            AddressBar(model: model)
            Divider()
            HStack(spacing: 0) {
                if model.showsTree {
                    PlacesPane(model: model).frame(width: 190)
                    Divider()
                }
                list.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.showsDetails {
                    Divider()
                    DetailsPane(model: model).frame(width: 250)
                }
            }
            if model.showsActivity { ActivityDrawer(center: center) }
            Divider()
            StatusBar(model: model, center: center)
        }
        .navigationTitle(model.title)
        .onAppear { model.reload() }
        .onChange(of: center.finishedCount) { model.reload() }
        .onChange(of: center.attentionCount) { model.showsActivity = true }
        .sheet(item: $model.sheet) { sheet in
            Group { switch sheet {
            case .unpackArchives(let urls):
                ExtractSheet(archives: Archive.distinct(urls), close: { model.sheet = nil }) { Jobs.unpack(Archive.distinct(urls), options: $0) }
            case .unpackEntries(let open, let paths):
                ExtractSheet(archives: [open.url], items: paths.map { countText($0.count) } ?? "everything", close: { model.sheet = nil }) {
                    Jobs.unpack(paths, of: open, options: $0)
                }
            case .convert(let urls): ConvertSheet(urls: urls) { model.showsActivity = true }
            case .comment(let open): CommentSheet(open: open)
            } }
        }
    }

    @ViewBuilder private var list: some View {
        if let open = model.archive {
            switch open.state {
            case .loading: ProgressView("Reading archive…")
            case .ready: table
            case .locked(let wasWrong): UnlockView(name: open.url.lastPathComponent, wasWrong: wasWrong) { open.unlock(with: $0) {} }
            case .failed(let error):
                ContentUnavailableView {
                    Label("Can’t open this archive", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.localizedDescription)
                    if let advice = error.recoverySuggestion { Text(advice) }
                } actions: {
                    RarFixButton(error: error) { open.reload() }
                    Button("Back to Folder") { model.goUp() }
                }
            }
        } else if let problem = model.problem {
            ContentUnavailableView("Can’t show this folder", systemImage: "folder.badge.questionmark", description: Text(problem))
        } else { table }
    }

    private var table: some View {
        FileTable(model: model, items: model.items, showsParent: model.canGoUp && model.query.isEmpty, selection: model.selection)
    }
}

private struct CommandBar: View {
    let model: BrowserModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Command.bar) { command in
                Button { command.run(in: model) } label: {
                    VStack(spacing: 5) {
                        Icon(symbol: command.symbol)
                            .font(.system(size: 21))
                            .frame(height: 26)
                        Text(command.title).font(.system(size: 11))
                    }
                    .frame(width: 66, height: 52)
                }
                .buttonStyle(BarButtonStyle())
                .disabled(!command.isEnabled(in: model))
                .help(command.help)
                if command == .delete { Divider().frame(height: 38).padding(.horizontal, 6) }
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
    }
}

struct Icon: View {
    let symbol: String

    var body: some View { Image(systemName: symbol).scaleEffect(x: Icons.isMirrored(symbol) ? -1 : 1) }
}

private struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration) }

    private struct Face: View {
        let configuration: Configuration
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.14 : isHovering ? 0.07 : 0), in: .rect(cornerRadius: 8))
                .opacity(isEnabled ? 1 : 0.35)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }
    }
}

private struct AddressBar: View {
    @Bindable var model: BrowserModel
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!model.canGoBack).help("Back")
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!model.canGoForward).help("Forward")
            Button { model.goUp() } label: { Image(systemName: "arrow.up") }.disabled(!model.canGoUp).help("Up one level")
            HStack(spacing: 6) {
                Image(systemName: model.archive == nil ? "folder" : "shippingbox")
                TextField("Address", text: $text).textFieldStyle(.plain).onSubmit { model.go(toAddress: text) }
                Menu {
                    ForEach(parents, id: \.self) { url in Button(url.path) { model.go(to: url) } }
                } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Enclosing folders")
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.background, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            TextField("Filter", text: $model.query, prompt: Text("Filter this list")).textFieldStyle(.roundedBorder).frame(width: 160)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.bar)
        .onAppear { text = model.address }
        .onChange(of: model.address) { text = model.address }
    }

    private var parents: [URL] {
        var url = model.diskFolder, all = [url]
        while url.path != "/" { url.deleteLastPathComponent(); all.append(url) }
        return all
    }
}

private struct PlacesPane: View {
    @Bindable var model: BrowserModel

    private var places: [(String, URL)] {
        let files = FileManager.default
        func folder(_ kind: FileManager.SearchPathDirectory) -> URL? { files.urls(for: kind, in: .userDomainMask).first }
        return [("house", files.homeDirectoryForCurrentUser), ("menubar.dock.rectangle", folder(.desktopDirectory)),
                ("doc", folder(.documentDirectory)), ("arrow.down.circle", folder(.downloadsDirectory))]
            .compactMap { symbol, url in url.map { (symbol, $0) } }
    }
    private var disks: [URL] {
        FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
    }

    var body: some View {
        List {
            Section("Places") { ForEach(places, id: \.1) { row($0.1, symbol: $0.0) } }
            if !model.favorites.isEmpty {
                Section("Favorites") {
                    ForEach(model.favorites, id: \.self) { url in
                        row(url, symbol: "star").contextMenu {
                            Button("Remove from Favorites") { model.favorites.removeAll { $0 == url } }
                        }
                    }
                }
            }
            Section("Disks") { ForEach(disks, id: \.self) { row($0, symbol: "internaldrive") } }
        }
        .listStyle(.sidebar)
        .listItemTint(.monochrome)
    }

    private func row(_ url: URL, symbol: String) -> some View {
        let isCurrent = model.archive == nil && model.diskFolder.path == url.path
        return Button { model.go(to: url) } label: {
            Label { Text(FileManager.default.displayName(atPath: url.path)) } icon: { Image(systemName: symbol).foregroundStyle(Color.primary) }
                .fontWeight(isCurrent ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct DetailsPane: View {
    let model: BrowserModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let open = model.archive, let listing = open.listing {
                    ArchiveSummary(url: open.url, listing: listing)
                } else if let url = model.targets.first, model.selection.count == 1 {
                    switch model.peek {
                    case .success(let listing): ArchiveSummary(url: url, listing: listing)
                    case .failure(let error):
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        RarFixButton(error: error) { model.loadPeek() }
                    case nil: ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    }
                } else {
                    Text(model.selection.count > 1 ? "\(countText(model.selection.count)) selected."
                         : "Select an archive to see what’s in it.").foregroundStyle(.secondary)
                }
                if model.archive != nil, model.selected.count == 1 { ItemSummary(item: model.selected[0]) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background.secondary)
    }
}

private struct ArchiveSummary: View {
    let url: URL
    let listing: ArchiveListing

    var body: some View {
        let onDisk = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        VStack(alignment: .leading, spacing: 12) {
            Text(url.lastPathComponent).font(.headline).lineLimit(2).truncationMode(.middle)
            if listing.totalSize > 0 { CargoGauge(packed: onDisk, unpacked: listing.totalSize) }
            Facts(rows: [
                ("Format", listing.formatName), ("Files", listing.fileCount.formatted()),
                ("Extracted", byteText(listing.totalSize)), ("On disk", byteText(onDisk)),
                ("Encrypted", listing.isEncrypted ? "Yes" : "No"), ("Can be changed", listing.editFormat == nil ? "No" : "Yes"),
            ] + (listing.traits.isEmpty ? [] : [("Features", listing.traits.joined(separator: ", "))]))
            if let comment = listing.comment {
                Text("Comment").font(.subheadline.weight(.semibold))
                Text(comment).font(.callout).textSelection(.enabled)
            }
        }
    }
}

private struct ItemSummary: View {
    let item: FileItem
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(item.name).font(.headline).lineLimit(2).truncationMode(.middle)
            Facts(rows: [("Type", item.kind), ("Size", item.size.map { "\($0.formatted()) bytes" }), ("CRC-32", item.checksum)]
                .compactMap { name, value in value.map { (name, $0) } })
        }
    }
}

private struct Facts: View {
    let rows: [(String, String)]
    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            ForEach(rows, id: \.0) { name, value in
                GridRow {
                    Text(name).foregroundStyle(.secondary)
                    Text(value).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.callout)
    }
}

/// How full the hold is: a row of crates, filled for the share of the original size still used.
private struct CargoGauge: View {
    let packed: Int64
    let unpacked: Int64

    var body: some View {
        let share = min(1, Double(packed) / Double(unpacked))
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                ForEach(0..<12, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(Double(index) < (share * 12).rounded(.up) ? Color.primary.opacity(0.6) : Color.primary.opacity(0.1))
                        .frame(height: 15)
                }
            }
            Text("Packed to \(share < 0.01 ? "less than " : "")\(max(share, 0.01), format: .percent.precision(.fractionLength(0))) of its full size").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StatusBar: View {
    @Bindable var model: BrowserModel
    let center: JobCenter

    var body: some View {
        HStack(spacing: 0) {
            Text(selectedText).frame(maxWidth: .infinity, alignment: .leading)
            Divider().padding(.horizontal, 10)
            Text(totalText).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.showsActivity.toggle() } label: {
                HStack(spacing: 6) {
                    if let job = center.current {
                        ProgressView(value: job.fraction).controlSize(.small).frame(width: 110)
                        Text(job.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                    } else { Text("Activity") }
                    Image(systemName: model.showsActivity ? "chevron.down" : "chevron.up").imageScale(.small)
                }
            }
            .buttonStyle(.plain).help("Show or hide the list of jobs")
        }
        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 12).frame(height: 26)
        .background(.bar)
    }

    private var selectedText: String {
        let items = model.selected
        return items.isEmpty ? "Nothing selected" : "Selected: " + describe(items)
    }
    private var totalText: String { "Total: " + describe(model.items) }

    private func describe(_ items: [FileItem]) -> String {
        let folders = items.filter(\.isFolder).count, files = items.count - folders
        var parts: [String] = []
        if folders > 0 { parts.append(countText(folders, "folder")) }
        if files > 0 || folders == 0 { parts.append(countText(files, "file")) }
        let size = items.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        if size > 0 { parts.append(byteText(size)) }
        return parts.joined(separator: ", ")
    }
}
