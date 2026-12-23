// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Cocoa
import Common
import FinderSync

/// Adds MacRAR's commands to Finder's context menu. It runs in Finder's sandboxed extension
/// process and can't touch files, so it passes the choice on to the app.
@objc(MenuProvider)
final class MenuProvider: FIFinderSync {
    override init() {
        super.init()
        watchDisks()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(watchDisks), name: name, object: nil)
        }
    }

    /// The menu only appears in folders the extension says it covers.
    @objc private func watchDisks() {
        let disks = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
        FIFinderSyncController.default().directoryURLs = Set(disks + [URL(fileURLWithPath: "/")])
    }

    override func menu(for kind: FIMenuKind) -> NSMenu? {
        guard kind == .contextualMenuForItems, let chosen = FIFinderSyncController.default().selectedItemURLs(),
              !chosen.isEmpty else { return nil }
        return menu(FinderMenuItem.items(for: chosen))
    }

    private func menu(_ items: [FinderMenuItem]) -> NSMenu {
        let menu = NSMenu()
        for entry in items {
            let item = NSMenuItem(title: entry.title, action: entry.action == nil ? nil : #selector(choose(_:)), keyEquivalent: "")
            // Finder keeps only a few properties of these items. The tag is one of them.
            item.tag = entry.action?.rawValue ?? 0
            item.image = Icons.menuImage(entry.symbol)
            if !entry.submenu.isEmpty { item.submenu = self.menu(entry.submenu) }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let action = FinderRequest.Action(rawValue: sender.tag),
              let chosen = FIFinderSyncController.default().selectedItemURLs(), !chosen.isEmpty,
              let link = FinderRequest(action: action, paths: chosen.map(\.path)).post() else { return }
        // MacRAR.app/Contents/PlugIns/FinderMenu.appex
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = action.needsWindow
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open([link], withApplicationAt: app, configuration: configuration) { _, error in
            if let error { NSLog("MacRAR's Finder menu couldn't open the app: %@", error.localizedDescription) }
        }
    }
}
