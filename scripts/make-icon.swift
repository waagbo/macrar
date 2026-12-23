// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// Makes the app icon in every size from the logo, which has a transparent background.
// Usage: swift make-icon.swift <logo.png> <output.iconset>
import AppKit

func bitmap(_ size: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else { fail("Usage: swift make-icon.swift <logo.png> <output.iconset>") }
guard let data = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])),
      let logo = NSBitmapImageRep(data: data)?.cgImage else { fail("Can't read \(CommandLine.arguments[1])") }

/// The part of the logo that isn't see-through.
func visibleBounds(of image: CGImage) -> CGRect {
    let width = image.width, height = image.height
    var alpha = [UInt8](repeating: 0, count: width * height)
    let context = CGContext(data: &alpha, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var (left, right, top, bottom) = (width, -1, height, -1)
    for y in 0..<height {
        for x in 0..<width where alpha[y * width + x] > 12 {
            left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
        }
    }
    guard right >= left else { fail("The logo is completely see-through") }
    return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
}

let bounds = visibleBounds(of: logo)
let mark = logo.cropping(to: bounds)!
print("Logo is \(Int(bounds.width)) x \(Int(bounds.height)) pixels")

let output = URL(fileURLWithPath: CommandLine.arguments[2])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let image = bitmap(pixels)
        let context = NSGraphicsContext(bitmapImageRep: image)!.cgContext
        context.interpolationQuality = .high
        // macOS shrinks icons that aren't rounded squares onto a tile of its own, so leave little margin.
        let room = CGFloat(pixels) * (points <= 32 ? 1 : 0.97)
        let factor = min(room / bounds.width, room / bounds.height)
        let size = CGSize(width: bounds.width * factor, height: bounds.height * factor)
        context.draw(mark, in: CGRect(x: (CGFloat(pixels) - size.width) / 2, y: (CGFloat(pixels) - size.height) / 2,
                                      width: size.width, height: size.height))
        context.flush()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    }
}
