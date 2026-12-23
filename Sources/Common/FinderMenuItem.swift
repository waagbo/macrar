// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the Finder menu offers for a selection.
public struct FinderMenuItem: Equatable, Sendable {
    public var title: String
    public var symbol: String
    /// Nil for the item that only holds the submenu.
    public var action: FinderRequest.Action?
    public var submenu: [FinderMenuItem] = []

    init(_ title: String, _ symbol: String, _ action: FinderRequest.Action?, submenu: [FinderMenuItem] = []) {
        self.title = title
        self.symbol = symbol
        self.action = action
        self.submenu = submenu
    }

    public static func items(for chosen: [URL]) -> [FinderMenuItem] {
        guard !chosen.isEmpty else { return [] }
        let pack = FinderMenuItem("Add to Archive…", "shippingbox", .pack)
        guard chosen.allSatisfy({ !$0.hasDirectoryPath && ArchiveName.isArchive($0.lastPathComponent) }) else { return [pack] }
        // Parts of one split archive have the same base name.
        let names = Set(chosen.map { ArchiveName.base($0.lastPathComponent) })
        let isOne = names.count == 1
        return [
            FinderMenuItem("Extract to…", "folder.badge.gearshape", .extractTo),
            FinderMenuItem("Extract Here", Icons.extract, .extractHere),
            FinderMenuItem(isOne ? "Extract to “\(names.first!)/”" : "Extract Each to Its Own Folder", "folder", .extractToFolder),
            FinderMenuItem("MacRAR", "shippingbox", nil, submenu: [
                FinderMenuItem("Open in MacRAR", "macwindow", .open),
                FinderMenuItem(isOne ? "Test Archive" : "Test Archives", "checkmark.shield", .test),
                pack,
            ]),
        ]
    }
}
