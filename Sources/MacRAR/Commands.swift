// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Common
import SwiftUI

/// Every command the browser has. The button bar, menus and context menu all use this list.
@MainActor
enum Command: String, CaseIterable, Identifiable {
    case pack, unpack, test, preview, delete, find, convert, repair, details
    case lock, recovery, comment

    nonisolated var id: String { rawValue }
    static let bar: [Command] = [.pack, .unpack, .test, .preview, .delete, .find, .convert, .details, .repair]

    var title: String {
        switch self {
        case .pack: "Pack"
        case .unpack: "Extract"
        case .test: "Test"
        case .preview: "Preview"
        case .delete: "Delete"
        case .find: "Search"
        case .convert: "Convert"
        case .repair: "Repair"
        case .details: "Details"
        case .lock: "Lock Archive…"
        case .recovery: "Add Recovery Data"
        case .comment: "Edit Comment…"
        }
    }

    var symbol: String {
        switch self {
        case .pack: "shippingbox"
        case .unpack: Icons.extract
        case .test: "checkmark.shield"
        case .preview: "eye"
        case .delete: "trash"
        case .find: "binoculars"
        case .convert: "arrow.triangle.2.circlepath"
        case .repair: "bandage"
        case .details: "list.clipboard"
        case .lock: "lock"
        case .recovery: "cross.case"
        case .comment: "text.bubble"
        }
    }

    var help: String {
        switch self {
        case .pack: "Pack the selected files into a new archive, or add files to the open one"
        case .unpack: "Extract the selected archives or files"
        case .test: "Check archives for damage"
        case .preview: "Look at the selected files without extracting them"
        case .delete: "Move files to the Trash, or delete them from the open archive"
        case .find: "Search for files by name, including inside archives"
        case .convert: "Make a copy of an archive in another format"
        case .repair: "Try to rescue a damaged RAR archive"
        case .details: "Show or hide the details pane"
        case .lock: "Stop a RAR archive from ever being changed"
        case .recovery: "Add data that helps repair a RAR archive later"
        case .comment: "Change the comment stored in a RAR archive"
        }
    }

    private var key: (String, NSEvent.ModifierFlags) {
        switch self {
        case .pack: ("p", .command)
        case .unpack: ("e", .command)
        case .test: ("t", .command)
        case .preview: ("y", .command)
        case .delete: ("\u{8}", .command)
        case .find: ("f", .command)
        case .convert: ("k", .command)
        case .details: ("i", .command)
        default: ("", [])
        }
    }

    func menuItem(key showsKey: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(BrowserWindowController.runCommand(_:)), keyEquivalent: showsKey ? key.0 : "")
        item.keyEquivalentModifierMask = key.1
        item.representedObject = rawValue
        item.toolTip = help
        return item
    }

    func isEnabled(in model: BrowserModel) -> Bool {
        switch self {
        case .pack: model.canPack
        case .unpack: model.canUnpack
        case .test, .convert: !model.targets.isEmpty
        case .preview: model.canPreview
        case .delete: model.canDelete
        case .find, .details: true
        case .repair: model.canRepair
        case .lock, .recovery, .comment: model.canMaintain
        }
    }

    func run(in model: BrowserModel) {
        switch self {
        case .pack: model.packCommand()
        case .unpack: model.unpackCommand()
        case .test: model.testCommand()
        case .preview: model.previewCommand()
        case .delete: model.deleteCommand()
        case .find: model.findCommand()
        case .convert: model.convertCommand()
        case .repair: model.repairCommand()
        case .details: model.showsDetails.toggle()
        case .lock: model.lockCommand()
        case .recovery: model.recoveryCommand()
        case .comment: model.commentCommand()
        }
    }
}

final class BrowserWindowController: NSWindowController, NSMenuItemValidation, NSWindowDelegate {
    let model: BrowserModel
    var onClose: () -> Void = {}

    init(model: BrowserModel) {
        self.model = model
        let window = NSWindow(contentViewController: NSHostingController(rootView: BrowserView(model: model)))
        window.setContentSize(NSSize(width: 1120, height: 680))
        window.minSize = NSSize(width: 780, height: 420)
        window.tabbingIdentifier = "browser"
        window.isRestorable = false
        window.center()
        super.init(window: window)
        window.delegate = self
        windowFrameAutosaveName = "Browser"
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    func windowWillClose(_ notification: Notification) { onClose() }
    func windowDidBecomeKey(_ notification: Notification) { model.reload() }

    @objc func runCommand(_ sender: NSMenuItem) {
        (sender.representedObject as? String).flatMap(Command.init)?.run(in: model)
    }
    @objc func goBack(_ sender: Any?) { model.goBack() }
    @objc func goForward(_ sender: Any?) { model.goForward() }
    @objc func goUp(_ sender: Any?) { model.goUp() }
    @objc func goToPlace(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { model.go(to: url) } }
    @objc func toggleTree(_ sender: Any?) { model.showsTree.toggle() }
    @objc func toggleActivity(_ sender: Any?) { model.showsActivity.toggle() }
    @objc func toggleFavorite(_ sender: Any?) { model.toggleFavorite() }
    @objc func newFolder(_ sender: Any?) { model.newFolder() }
    @objc func revealInFinder(_ sender: Any?) { model.revealInFinder() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(runCommand):
            guard let command = (item.representedObject as? String).flatMap(Command.init) else { return false }
            if command == .details { item.state = model.showsDetails ? .on : .off }
            return command.isEnabled(in: model)
        case #selector(goBack): return model.canGoBack
        case #selector(goForward): return model.canGoForward
        case #selector(goUp): return model.canGoUp
        case #selector(newFolder): return model.archive == nil
        case #selector(toggleTree): item.state = model.showsTree ? .on : .off
        case #selector(toggleActivity): item.state = model.showsActivity ? .on : .off
        case #selector(toggleFavorite):
            item.title = model.favorites.contains { $0.path == model.diskFolder.path } ? "Remove This Folder" : "Add This Folder"
        default: break
        }
        return true
    }
}
