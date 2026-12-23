// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import Common
import SwiftUI

/// Carries out what was chosen in the Finder menu. Quick jobs show nothing unless they take a
/// while or need the user. If MacRAR was only started for this, it quits again afterwards.
@MainActor
final class FinderRequests {
    private unowned let app: AppDelegate
    private var progress: NSWindow?
    private var followed: [Job] = []
    private var keepsWindow = false
    private var wasDismissed = false
    private var hasAsked = false
    private var watcher: Task<Void, Never>?
    /// Whether MacRAR was started by the Finder menu and has no other reason to stay open.
    var isOnlyHelping = false

    init(app: AppDelegate) { self.app = app }

    func handle(_ request: FinderRequest) {
        let urls = request.paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return quitIfDone() }
        let archives = Archive.distinct(urls)
        switch request.action {
        case .open: archives.forEach(app.open)
        case .pack: app.showCreator(with: urls)
        case .extractTo: askWhere(archives)
        case .extractHere: extract(archives, folders: .never)
        case .extractToFolder: extract(archives, folders: .always)
        case .test: follow(Jobs.test(archives), staysOpen: true)
        }
        if request.action.needsWindow { NSApp.activate() }
    }

    private func extract(_ archives: [URL], folders: FolderPolicy) {
        var options = UnpackOptions()
        options.destination = nil // next to each archive, whatever the settings say
        options.folders = folders
        options.reveals = false // the user is looking at that folder already
        follow(Jobs.unpack(archives, options: options))
    }

    private func askWhere(_ archives: [URL]) {
        var window: NSWindow?
        let view = ExtractSheet(archives: archives, close: { window?.close() }) { [weak self] options in
            self?.follow(Jobs.unpack(archives, options: options))
        }
        window = app.show(view, title: archives.count == 1 ? archives[0].lastPathComponent : "Extract",
                          size: view.size, isResizable: false)
    }

    /// Watches these jobs until they are over, in a small window if there is something to see.
    private func follow(_ jobs: [Job], staysOpen: Bool = false) {
        followed += jobs
        keepsWindow = keepsWindow || staysOpen
        wasDismissed = false
        guard watcher == nil else { return }
        watcher = Task {
            // Small archives are done before a window could be read.
            try? await Task.sleep(for: .milliseconds(400))
            while true {
                let needsUser = followed.contains(where: \.needsReading)
                let isOver = followed.allSatisfy(\.isFinished)
                if needsUser || !wasDismissed && (keepsWindow || !isOver) { present(needsUser: needsUser) }
                if isOver {
                    if !needsUser, !keepsWindow { progress?.close() }
                    break
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            followed = []
            keepsWindow = false
            watcher = nil
            quitIfDone()
        }
    }

    private func present(needsUser: Bool) {
        if progress == nil {
            progress = app.show(ActivityDrawer(center: .shared).frame(width: 520), title: "MacRAR", size: NSSize(width: 520, height: 170),
                                isResizable: false)
            hasAsked = false
        }
        if needsUser, !hasAsked {
            hasAsked = true
            NSApp.activate()
        }
    }

    func windowClosed(_ window: NSWindow?) {
        if let window, window === progress {
            progress = nil
            wasDismissed = true
            // Nobody is going to type those passwords any more.
            for job in followed where job.needsReading { JobCenter.shared.cancel(job) }
            followed.removeAll(where: \.needsReading)
            // A job that was tried again isn't followed any more, but must end before MacRAR quits.
            let running = JobCenter.shared.jobs.filter { !$0.isFinished && !$0.needsReading }
            if isOnlyHelping, watcher == nil, !running.isEmpty {
                follow(running)
                wasDismissed = true
            }
        }
        DispatchQueue.main.async { [self] in quitIfDone() }
    }

    private func quitIfDone() {
        guard isOnlyHelping, !app.hasWindows, watcher == nil, !JobCenter.shared.isRunning else { return }
        NSApp.terminate(nil)
    }
}

enum FinderMenu {
    /// Asks macOS's own list of extensions. FIFinderSyncController.isExtensionEnabled says no for
    /// apps signed to run locally, even when the menu is on.
    static func isOn() async -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
            process.arguments = ["-m", "-i", id + ".FinderMenu"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return text.split(separator: "\n").contains { $0.hasPrefix("+") }
        }.value
    }
}
