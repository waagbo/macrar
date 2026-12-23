// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Something chosen in the Finder menu, handed from the extension to the app.
///
/// The app is opened with a link, but the link only holds a random ID. What to do is on a private
/// pasteboard with that ID in its name, so a web page can't make the app do anything by opening
/// such a link itself.
public struct FinderRequest: Codable, Equatable, Sendable {
    public enum Action: Int, Codable, CaseIterable, Sendable {
        case extractTo = 1, extractHere, extractToFolder, open, test, pack

        /// Whether the app has something to show, rather than just working in the background.
        public var needsWindow: Bool { self == .extractTo || self == .open || self == .pack }
    }

    public static let scheme = "macrar"
    private static let type = NSPasteboard.PasteboardType("com.waagbo.macrar.finder-request")

    public var action: Action
    public var paths: [String]

    public init(action: Action, paths: [String]) {
        self.action = action
        self.paths = paths
    }

    /// Leaves the request for the app and returns the link to open it with.
    public func post() -> URL? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        let id = UUID().uuidString
        let board = Self.pasteboard(id)
        board.clearContents()
        guard board.setData(data, forType: Self.type) else { return nil }
        return URL(string: "\(Self.scheme)://finder/\(id)")
    }

    /// Picks up the request a link refers to. Works once for each.
    public static func take(_ link: URL) -> FinderRequest? {
        guard link.scheme == scheme, link.host() == "finder", UUID(uuidString: link.lastPathComponent) != nil else { return nil }
        let board = pasteboard(link.lastPathComponent)
        defer { board.releaseGlobally() }
        guard let data = board.data(forType: type),
              let request = try? JSONDecoder().decode(FinderRequest.self, from: data),
              !request.paths.isEmpty, request.paths.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
        return request
    }

    private static func pasteboard(_ id: String) -> NSPasteboard { NSPasteboard(name: .init("com.waagbo.macrar.finder." + id)) }
}
