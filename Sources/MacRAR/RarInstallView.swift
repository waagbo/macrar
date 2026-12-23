// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ArchiveKit
import SwiftUI

/// Whether RARLAB's `rar` can run, kept up to date for every window.
@MainActor @Observable
final class RarStatus {
    static let shared = RarStatus()

    private(set) var tool = RarTools.status

    func refresh() { tool = RarTools.status }

    /// Starts the tool to find out for sure whether macOS allows it.
    func confirm() async { tool = await RarTools.confirm() }
}

/// The way out of an error about RARLAB's `rar`: install or allow it, then try again.
/// Shows nothing for other errors.
struct RarFixButton: View {
    let error: ArchiveError
    var retry: (() -> Void)?

    var body: some View {
        switch error {
        case .rarMissing, .rarBlocked:
            switch RarStatus.shared.tool {
            case .missing: Button("Install…") { show(.offer) }
            case .needsApproval: Button("Allow…") { show(.approval) }
            case .ready: if let retry { Button("Try Again", action: retry) }
            }
        default: EmptyView()
        }
    }

    private func show(_ step: RarInstallModel.Step) { (NSApp.delegate as? AppDelegate)?.showRarInstaller(at: step) }
}

@MainActor @Observable
final class RarInstallModel {
    enum Step { case offer, working(String), licence(RarInstaller.Download), approval, done, failed(ArchiveError) }

    private(set) var step: Step
    @ObservationIgnored private var task: Task<Void, Never>?

    init(step: Step = .offer) { self.step = step }

    func download() {
        step = .working("Downloading the *rar* binary from RARLAB.")
        run { .licence(try await RarInstaller.download(try await RarInstaller.findPackage())) }
    }

    func install(_ download: RarInstaller.Download) {
        step = .working("Installing…")
        run {
            try RarInstaller.install(download)
            return await Self.isAllowed() ? .done : .approval
        }
    }

    func checkAgain() {
        step = .working("Checking…")
        run { await Self.isAllowed() ? .done : .approval }
    }

    func stop() {
        task?.cancel()
        if case .licence(let download) = step { download.discard() }
    }

    private static func isAllowed() async -> Bool {
        await RarStatus.shared.confirm()
        return if case .ready = RarStatus.shared.tool { true } else { false }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Step) {
        task = Task {
            do {
                let next = try await work()
                if Task.isCancelled, case .licence(let download) = next { download.discard() } else { step = next }
            } catch is CancellationError {} catch { step = .failed(ArchiveError(error)) }
        }
    }
}

/// Offers RARLAB's `rar` the first time MacRAR runs without it, and later from Settings.
struct RarInstallView: View {
    let model: RarInstallModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
            Spacer(minLength: 0)
            HStack {
                Link("Download page", destination: RarInstaller.page).font(.callout)
                Spacer()
                buttons
            }
        }
        .padding(22)
        .frame(width: 520, height: 400)
        .onDisappear { model.stop() }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .offer:
            title("Download *rar* from *RARLAB*?")
            Text("MacRAR opens RAR archives by itself. Creating, changing and repairing them does however require the official *rar* binary, which the licence prevents MacRAR from including directly.")
            Text("*rar* is trial software. Just like WinRAR, you are expected to register it if you use it for more than 40 days.").foregroundStyle(.secondary)
            Text("*RARLAB* provides unsigned binaries. As a result, macOS will issue a warning. Make sure that you choose *Done* to keep the file from being deleted.")
            Text("Do you want to download and install *rar* from rarlab.com?")
        case .working(let what):
            title("RAR Binaries")
            ProgressView { Text(LocalizedStringKey(what)) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .licence(let download):
            title("RAR \(download.version) licence")
            ScrollView {
                Text(download.licence).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .background(.background, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        case .approval:
            title("One more step: allow “rar”")
            Text("The tool is installed, but macOS blocks programs that aren’t signed by a registered developer, and RARLAB’s isn’t. If you trust RARLAB:")
            VStack(alignment: .leading, spacing: 6) {
                Text("1.  Open Privacy & Security and scroll down to Security.")
                Text("2.  Click Allow Anyway next to “rar”.")
                Text("3.  Come back and click Check Again. If macOS asks once more, choose Open Anyway.")
            }
        case .done:
            title("RAR is ready")
            Text("You can now create, change and repair RAR archives.")
        case .failed(let error):
            title("That didn’t work")
            Text(error.localizedDescription)
            Text("You can try again, or get the package from RARLAB’s download page yourself.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.step {
        case .offer:
            Button("Not Now", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            Button("Download") { model.download() }.keyboardShortcut(.defaultAction)
        case .working: Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
        case .licence(let download):
            Button("Decline", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            Button("Agree and Install") { model.install(download) }
        case .approval:
            Button("Open Privacy & Security") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Security")!)
            }
            Button("Check Again") { model.checkAgain() }.keyboardShortcut(.defaultAction)
        case .done: Button("Done", action: close).keyboardShortcut(.defaultAction)
        case .failed:
            Button("Close", role: .cancel, action: close).keyboardShortcut(.cancelAction)
            Button("Try Again") { model.download() }.keyboardShortcut(.defaultAction)
        }
    }

    private func title(_ text: LocalizedStringKey) -> some View { Text(text).font(.title2.weight(.semibold)) }
}
