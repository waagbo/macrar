// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Icons come from Apple's SF Symbols.
public enum Icons {
    /// A box with an arrow coming out to the right. Apple's points left, so it's drawn mirrored.
    public static let extract = "shippingbox.and.arrow.backward"

    public static func isMirrored(_ symbol: String) -> Bool { symbol == extract }

    /// For menus, where it takes the text colour. A mirrored icon becomes a plain picture,
    /// because Finder gets these from another process and can't run drawing code.
    public static func menuImage(_ symbol: String) -> NSImage? {
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return nil }
        defer { image.isTemplate = true }
        guard isMirrored(symbol) else { return image }
        let mirrored = NSImage(size: image.size)
        for scale in [1.0, 2.0] {
            guard let picture = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int((image.size.width * scale).rounded(.up)),
                pixelsHigh: Int((image.size.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
            picture.size = image.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
            let flip = NSAffineTransform()
            flip.translateX(by: image.size.width, yBy: 0)
            flip.scaleX(by: -1, yBy: 1)
            flip.concat()
            image.draw(in: NSRect(origin: .zero, size: image.size))
            NSGraphicsContext.restoreGraphicsState()
            mirrored.addRepresentation(picture)
        }
        mirrored.isTemplate = true
        return mirrored
    }
}
