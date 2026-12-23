// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

struct AboutView: View {
    private static func info(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "" }

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
                Text("MacRAR").font(.title.bold())
                Text("Version \(Self.info("CFBundleShortVersionString"))").foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 16) {
                section("Copyright") { Text(Self.info("NSHumanReadableCopyright")) }
                section("Licence") {
                    Text("""
                    MacRAR is free software: you can redistribute it and/or modify it under the terms of the \
                    [GNU General Public License](https://www.gnu.org/licenses/gpl-3.0.html) as published by the \
                    Free Software Foundation, either version 3 of the License, or (at your option) any later version.
                    """)
                    Text("""
                    It is distributed in the hope that it will be useful, but without any warranty; without even the \
                    implied warranty of merchantability or fitness for a particular purpose.
                    """)
                }
                section("Credits") {
                    Text("7z support is built from the [7-Zip](https://7-zip.org) source by Igor Pavlov (GNU LGPL).")
                    Text("Torrent7z archives are packed with the encoder from 7-Zip 4.65, also by Igor Pavlov (public domain).")
                    Text("RAR archives are opened with the [UnRAR](https://www.rarlab.com/rar_add.htm) source by Alexander Roshal (UnRAR licence).")
                    Text("They are created with the rar tool by [RARLAB](https://www.rarlab.com), installed separately.")
                }
                Text("Not affiliated with 7-Zip, RARLAB or win.rar GmbH.").foregroundStyle(.secondary)
            }
            .font(.callout)
            .textSelection(.enabled)

            HStack {
                Button("Show Licences") {
                    if let folder = Bundle.main.url(forResource: "Licences", withExtension: nil) { NSWorkspace.shared.open(folder) }
                }
                Button("Source Code") { NSWorkspace.shared.open(URL(string: "https://github.com/waagbo/macrar")!) }
            }
        }
        .padding(EdgeInsets(top: 12, leading: 28, bottom: 24, trailing: 28))
        .frame(width: 440)
        .fixedSize()
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content().fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
