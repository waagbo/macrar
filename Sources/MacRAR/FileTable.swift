// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Quartz
import SwiftUI

/// The details list. It shows a disk folder or a folder in an archive the same way.
struct FileTable: NSViewRepresentable {
    let model: BrowserModel
    let items: [FileItem]
    let showsParent: Bool
    let selection: Set<String>

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = PreviewingTableView()
        let coordinator = context.coordinator
        coordinator.table = table
        table.coordinator = coordinator
        table.style = .fullWidth
        table.rowHeight = 22
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = .solidVerticalGridLineMask
        table.setAccessibilityLabel("Files")
        let widths: [FileItem.Column: CGFloat] = [.name: 240, .size: 78, .packed: 78, .kind: 130, .modified: 146, .checksum: 78]
        for column in FileItem.Column.allCases {
            let view = NSTableColumn(identifier: .init(column.rawValue))
            view.title = column.title
            view.width = widths[column]!
            view.minWidth = 60
            view.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: ![.size, .packed, .modified].contains(column))
            if column == .size || column == .packed { view.headerCell.alignment = .right }
            table.addTableColumn(view)
        }
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.openClicked)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.registerForDraggedTypes([.fileURL])
        let menu = NSMenu()
        menu.delegate = coordinator
        table.menu = menu
        table.sortDescriptors = [NSSortDescriptor(key: FileItem.Column.name.rawValue, ascending: true)]
        model.showPreview = { [weak coordinator] in coordinator?.showPreview($0) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.fitNameColumn),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        // Start in the list, so arrow keys and Space work straight away.
        DispatchQueue.main.async { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.show(items, showsParent: showsParent, selection: selection)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSFilePromiseProviderDelegate,
                             @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
        let model: BrowserModel
        weak var table: PreviewingTableView?
        private var source: [FileItem] = []
        private var rows: [FileItem] = []
        private var showsParent = false
        private var previews: [URL] = []
        private var dragBatch: DragBatch?
        private var isUpdating = false

        init(model: BrowserModel) { self.model = model }

        func show(_ items: [FileItem], showsParent: Bool, selection: Set<String>) {
            guard let table else { return }
            isUpdating = true
            defer { isUpdating = false }
            if items != source || showsParent != self.showsParent || rows.isEmpty {
                source = items
                self.showsParent = showsParent
                // Hide columns that would be empty for everything here.
                let isArchive = model.archive != nil
                column(.packed)?.isHidden = !items.contains { $0.packed != nil }
                column(.checksum)?.isHidden = !isArchive || !items.contains { $0.checksum != nil }
                fitNameColumn()
                resort()
                table.reloadData()
            }
            let wanted = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
            if wanted != table.selectedRowIndexes {
                table.selectRowIndexes(wanted, byExtendingSelection: false)
                if let first = wanted.first { table.scrollRowToVisible(first) }
            }
        }

        /// Gives the name column whatever the others leave, so none end up out of view.
        @objc func fitNameColumn() {
            guard let table, let name = column(.name), let width = table.enclosingScrollView?.contentSize.width, width > 0 else { return }
            let others = table.tableColumns.filter { !$0.isHidden && $0 !== name }.reduce(0) { $0 + $1.width + table.intercellSpacing.width }
            name.width = max(180, width - others - table.intercellSpacing.width)
        }

        private func column(_ column: FileItem.Column) -> NSTableColumn? { table?.tableColumn(withIdentifier: .init(column.rawValue)) }

        private func resort() {
            let order = table?.sortDescriptors.first
            rows = (showsParent ? [.parent] : []) + FileItem.sort(
                source, by: order?.key.flatMap(FileItem.Column.init) ?? .name, ascending: order?.ascending ?? true)
        }

        // MARK: Rows

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            isUpdating = true
            resort()
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(rows.indices.filter { model.selection.contains(rows[$0].id) }), byExtendingSelection: false)
            isUpdating = false
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = FileItem.Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let cell = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? NSTableCellView
                ?? makeCell(column, tableColumn.identifier)
            let item = rows[row]
            let isParent = item.source == .parent
            switch column {
            case .name:
                cell.textField?.stringValue = item.name
                cell.textField?.setAccessibilityLabel(isParent ? "Enclosing folder" : item.isEncrypted ? "\(item.name), encrypted" : item.name)
                cell.imageView?.image = isParent
                    ? NSImage(systemSymbolName: "arrow.turn.left.up", accessibilityDescription: nil) : item.icon
            case .size: cell.textField?.stringValue = item.size.map(byteText) ?? ""
            case .packed: cell.textField?.stringValue = item.packed.map(byteText) ?? ""
            case .kind: cell.textField?.stringValue = item.isEncrypted ? item.kind + ", encrypted" : item.kind
            case .modified: cell.textField?.stringValue = item.modified?.formatted(date: .abbreviated, time: .shortened) ?? ""
            case .checksum: cell.textField?.stringValue = item.checksum ?? ""
            }
            return cell
        }

        private func makeCell(_ column: FileItem.Column, _ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(label)
            cell.textField = label
            var leading = cell.leadingAnchor
            if column == .name {
                let icon = NSImageView()
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                cell.imageView = icon
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 17), icon.heightAnchor.constraint(equalToConstant: 17),
                ])
                leading = icon.trailingAnchor
            } else {
                label.textColor = .secondaryLabelColor
                label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)
                if column == .size || column == .packed { label.alignment = .right }
            }
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leading, constant: column == .name ? 6 : 2),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].source != .parent }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else { return }
            model.selection = Set(table.selectedRowIndexes.map { rows[$0].id })
        }

        // MARK: Opening and previewing

        @objc func openClicked() {
            if let row = table?.clickedRow, rows.indices.contains(row) { model.open(rows[row]) }
        }

        func openSelection() {
            if let row = table?.selectedRowIndexes.first { model.open(rows[row]) }
        }

        func showPreview(_ urls: [URL]) {
            previews = urls
            guard let table, let panel = QLPreviewPanel.shared() else { return }
            table.window?.makeFirstResponder(table)
            panel.isVisible ? panel.reloadData() : panel.makeKeyAndOrderFront(nil)
        }

        func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previews.count }
        func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { previews[index] as NSURL }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            if rows.indices.contains(table.clickedRow), !table.selectedRowIndexes.contains(table.clickedRow) {
                table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
            }
            for command in [Command.unpack, .test, .preview, nil, .pack, .convert, .repair, nil, .delete] {
                if let command { menu.addItem(command.menuItem(key: false)) } else { menu.addItem(.separator()) }
            }
        }

        // MARK: Dragging out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            let item = rows[row]
            switch item.source {
            case .parent: return nil
            case .disk(let url): return url as NSURL
            case .entry(let path):
                let provider = NSFilePromiseProvider(fileType: item.type.identifier, delegate: self)
                provider.userInfo = path
                return provider
            }
        }

        func tableView(_ tableView: NSTableView, draggingSession: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes indexes: IndexSet) {
            beginDrag(indexes.compactMap { rows[$0].entryPath })
        }

        func beginDrag(_ paths: [String]) { dragBatch = model.archive.map { DragBatch(paths: paths, open: $0) } }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
            ((provider.userInfo as? String) as NSString?)?.lastPathComponent ?? "Item"
        }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                             completionHandler: @escaping (Error?) -> Void) {
            Task { @MainActor in
                do {
                    guard let path = provider.userInfo as? String, let batch = dragBatch else { throw CocoaError(.fileNoSuchFile) }
                    try await batch.deliver(path, to: url)
                    completionHandler(nil)
                } catch { completionHandler(error) }
            }
        }

        // MARK: Dropping in

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard info.draggingSource == nil, model.archive == nil || model.canPack else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            // Let the drag finish before any question appears.
            DispatchQueue.main.async { self.model.receive(urls) }
            return true
        }
    }
}

/// Finder asks for each dragged item separately. This unpacks them all once, as a job that can
/// ask for a password, and hands them out.
@MainActor
final class DragBatch {
    private let paths: [String]
    private let open: OpenArchive
    private var work: Task<[URL], Error>?

    init(paths: [String], open: OpenArchive) {
        self.paths = paths
        self.open = open
    }

    func deliver(_ path: String, to url: URL) async throws {
        if work == nil {
            work = Task { [paths, open] in
                guard let listing = open.listing else { throw CocoaError(.fileNoSuchFile) }
                return try await Jobs.copies(of: paths, in: open, listing: listing)
            }
        }
        let ready = try await work!.value
        guard ready.count == paths.count, let index = paths.firstIndex(of: path) else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.copyItem(at: ready[index], to: url)
    }
}

final class PreviewingTableView: NSTableView {
    weak var coordinator: FileTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .carriageReturn?, .enter?: coordinator?.openSelection()
        case .delete? where !event.modifierFlags.contains(.command): coordinator?.model.goUp()
        default:
            if event.charactersIgnoringModifiers == " " { coordinator?.model.previewCommand() } else { super.keyDown(with: event) }
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = coordinator
        panel.delegate = coordinator
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}
