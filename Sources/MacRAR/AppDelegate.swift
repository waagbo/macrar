// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Common
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var browsers: [BrowserWindowController] = []
    private var others: [NSWindow] = []
    private var settings: NSWindow?
    private var about: NSWindow?
    private var installer: NSWindow?
    private let recentMenu = NSMenu(title: "Open Recent")
    private let favoriteMenu = NSMenu(title: "Favorites")
    private lazy var finder = FinderRequests(app: self)
    private var isLaunched = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Preferences.registerDefaults()
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TemporaryFolder.removeOld()
        // The link from the Finder menu may arrive just before or just after this.
        DispatchQueue.main.async { [self] in
            isLaunched = true
            guard !finder.isOnlyHelping else { return }
            if browsers.isEmpty { newBrowser() }
            NSApp.activate()
            offerRarOnce()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { newBrowser() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme == FinderRequest.scheme else { open(url); continue }
            // A link that didn't come from the Finder menu has nothing waiting for it.
            guard let request = FinderRequest.take(url) else { continue }
            if !isLaunched { finder.isOnlyHelping = true }
            finder.handle(request)
        }
    }

    var hasWindows: Bool { !browsers.isEmpty || !others.isEmpty }

    /// On the first run without RARLAB's `rar`, offers to fetch it.
    private func offerRarOnce() {
        let key = "offeredRarTools"
        guard RarTools.status == .missing, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        showRarInstaller()
    }

    func showRarInstaller(at step: RarInstallModel.Step = .offer) {
        if installer == nil {
            installer = show(RarInstallView(model: RarInstallModel(step: step)) { [weak self] in self?.installer?.close() },
                             title: "RAR Binaries", size: NSSize(width: 520, height: 400), isResizable: false)
        }
        installer?.makeKeyAndOrderFront(nil)
    }

    func applicationDidBecomeActive(_ notification: Notification) { RarStatus.shared.refresh() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard JobCenter.shared.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit while a job is running?"
        alert.informativeText = "The job will stop. Existing archives stay as they were."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }

    // MARK: Windows

    @discardableResult
    func newBrowser() -> BrowserWindowController {
        finder.isOnlyHelping = false
        let model = BrowserModel(folder: browsers.last?.model.diskFolder ?? FileManager.default.homeDirectoryForCurrentUser)
        model.pack = { [weak self] in self?.showCreator(with: $0) }
        model.find = { [weak self, weak model] in self?.showSearch(in: $0, for: model) }
        let controller = BrowserWindowController(model: model)
        controller.onClose = { [weak self, weak controller] in self?.browsers.removeAll { $0 === controller } }
        browsers.append(controller)
        controller.showWindow(nil)
        return controller
    }

    /// Reuses the front window unless it already has an archive open.
    func open(_ url: URL) {
        let front = browsers.first { $0.window?.isMainWindow == true } ?? browsers.last
        let controller = front.flatMap { $0.model.archive == nil ? $0 : nil } ?? newBrowser()
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        isFolder.boolValue ? controller.model.go(to: url) : controller.model.open(archive: url)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func showCreator(with sources: [URL]) {
        let model = CreateModel(sources: sources)
        let window = show(CreateView(model: model), title: "New Archive", size: NSSize(width: 480, height: 560))
        model.close = { [weak window] in window?.close() }
    }

    func showSearch(in folder: URL, for browser: BrowserModel?) {
        show(SearchView(model: SearchModel(folder: folder)) { [weak self, weak browser] hit in
            guard let self else { return }
            let controller = browsers.first { $0.model === browser } ?? browsers.last ?? newBrowser()
            if hit.entryPath != nil {
                controller.model.open(archive: hit.url, showing: hit.entryPath)
            } else {
                controller.model.go(to: hit.url.deletingLastPathComponent())
                controller.model.selection = [hit.url.path]
            }
            controller.window?.makeKeyAndOrderFront(nil)
        }, title: "Search", size: NSSize(width: 640, height: 520))
    }

    @objc func showSettings(_ sender: Any?) {
        if settings == nil { settings = show(SettingsView { [weak self] in self?.showRarInstaller() }, title: "Settings", size: NSSize(width: 500, height: 600)) }
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc func showAbout(_ sender: Any?) {
        if about == nil { about = show(AboutView(), title: "About MacRAR", isResizable: false) }
        about?.makeKeyAndOrderFront(nil)
    }

    /// Without a size, the window fits the view.
    @discardableResult
    func show(_ view: some View, title: String, size: NSSize? = nil, isResizable: Bool = true) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = isResizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        if let size { window.setContentSize(size) }
        window.center()
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        others.append(window)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        others.removeAll { $0 === notification.object as? NSWindow }
        if settings === notification.object as? NSWindow { settings = nil }
        if about === notification.object as? NSWindow { about = nil }
        if installer === notification.object as? NSWindow { installer = nil }
        finder.windowClosed(notification.object as? NSWindow)
    }

    // MARK: Menu commands

    @objc func newArchive(_ sender: Any?) { showCreator(with: []) }
    @objc func newWindow(_ sender: Any?) { newBrowser() }
    @objc func openArchive(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Choose an archive to open."
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }
    @objc func openRecent(_ sender: NSMenuItem) { if let url = sender.representedObject as? URL { open(url) } }
    @objc func clearRecent(_ sender: Any?) { NSDocumentController.shared.clearRecentDocuments(nil) }

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        @discardableResult
        func menu(_ title: String, _ menu: NSMenu? = nil, _ build: (NSMenu) -> Void = { _ in }) -> NSMenu {
            let menu = menu ?? NSMenu(title: title)
            build(menu)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func add(_ menu: NSMenu, _ commands: [Command]) { commands.forEach { menu.addItem($0.menuItem()) } }

        menu("MacRAR") {
            add($0, "About MacRAR", #selector(showAbout(_:)))
            $0.addItem(.separator())
            add($0, "Settings…", #selector(showSettings(_:)), ",")
            $0.addItem(.separator())
            add($0, "Hide MacRAR", #selector(NSApplication.hide(_:)), "h")
            add($0, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
            add($0, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
            $0.addItem(.separator())
            add($0, "Quit MacRAR", #selector(NSApplication.terminate(_:)), "q")
        }
        menu("File") {
            add($0, "New Archive…", #selector(newArchive(_:)), "n")
            add($0, "New Window", #selector(newWindow(_:)), "n", [.command, .option])
            add($0, "New Folder", #selector(BrowserWindowController.newFolder(_:)), "n", [.command, .shift])
            add($0, "Open Archive…", #selector(openArchive(_:)), "o")
            recentMenu.delegate = self
            add($0, "Open Recent", nil).submenu = recentMenu
            $0.addItem(.separator())
            add($0, "Show in Finder", #selector(BrowserWindowController.revealInFinder(_:)), "r", [.command, .shift])
            add($0, "Close", #selector(NSWindow.performClose(_:)), "w")
        }
        menu("Edit") {
            add($0, "Undo", Selector(("undo:")), "z")
            add($0, "Redo", Selector(("redo:")), "z", [.command, .shift])
            $0.addItem(.separator())
            add($0, "Cut", #selector(NSText.cut(_:)), "x")
            add($0, "Copy", #selector(NSText.copy(_:)), "c")
            add($0, "Paste", #selector(NSText.paste(_:)), "v")
            add($0, "Select All", #selector(NSText.selectAll(_:)), "a")
        }
        menu("Commands") {
            add($0, [.pack, .unpack, .test, .preview, .delete])
            $0.addItem(.separator())
            add($0, [.comment, .recovery, .lock])
        }
        menu("Tools") { add($0, [.find, .convert, .repair]) }
        favoriteMenu.delegate = self
        menu("Favorites", favoriteMenu)
        menu("View") {
            $0.addItem(Command.details.menuItem())
            add($0, "Places", #selector(BrowserWindowController.toggleTree(_:)), "s", [.command, .option])
            add($0, "Activity", #selector(BrowserWindowController.toggleActivity(_:)), "j")
            $0.addItem(.separator())
            add($0, "Back", #selector(BrowserWindowController.goBack(_:)), "[")
            add($0, "Forward", #selector(BrowserWindowController.goForward(_:)), "]")
            add($0, "Up One Level", #selector(BrowserWindowController.goUp(_:)), "\u{F700}")
        }
        NSApp.windowsMenu = menu("Window") {
            add($0, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
            add($0, "Zoom", #selector(NSWindow.performZoom(_:)))
        }
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func addAll(_ urls: [URL], _ action: Selector) {
            for url in urls {
                let item = menu.addItem(withTitle: url.lastPathComponent, action: action, keyEquivalent: "")
                item.representedObject = url
                item.toolTip = url.path
            }
        }
        if menu === recentMenu {
            addAll(NSDocumentController.shared.recentDocumentURLs, #selector(openRecent(_:)))
            menu.addItem(.separator())
            menu.addItem(withTitle: "Clear Menu", action: #selector(clearRecent(_:)), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Add This Folder", action: #selector(BrowserWindowController.toggleFavorite(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            addAll(Preferences.favorites, #selector(BrowserWindowController.goToPlace(_:)))
        }
    }
}
