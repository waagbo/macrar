// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// Arranges the window of a mounted disk image: MacRAR on the left, Applications on the right and an arrow between.
// Finder keeps that in a file called .DS_Store. Writing it here needs no permission to control Finder.
// Usage: swift dmg-layout.swift </Volumes/name>
import AppKit

let size = NSSize(width: 640, height: 400), iconY = 185, appX = 165, folderX = 475

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("Usage: swift dmg-layout.swift </Volumes/name>") }
let volume = URL(fileURLWithPath: CommandLine.arguments[1])

// MARK: The picture behind the icons

func picture(scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Always light, since Finder writes the names in black on a picture.
    NSGradient(starting: NSColor(white: 0.93, alpha: 1), ending: NSColor(white: 0.99, alpha: 1))!.draw(in: NSRect(origin: .zero, size: size), angle: 90)

    let y = size.height - CGFloat(iconY), middle = size.width / 2, arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: middle - 36, y: y)); arrow.line(to: NSPoint(x: middle + 36, y: y))
    arrow.move(to: NSPoint(x: middle + 14, y: y + 22)); arrow.line(to: NSPoint(x: middle + 36, y: y)); arrow.line(to: NSPoint(x: middle + 14, y: y - 22))
    (arrow.lineWidth, arrow.lineCapStyle, arrow.lineJoinStyle) = (9, .round, .round)
    NSColor(red: 0.27, green: 0.62, blue: 0.65, alpha: 1).setStroke()
    arrow.stroke()

    let text = NSAttributedString(string: "Drag MacRAR to the Applications folder", attributes: [
        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(white: 0.35, alpha: 1),
    ])
    text.draw(at: NSPoint(x: (size.width - text.size().width) / 2, y: 48))
    return rep
}

let folder = volume.appendingPathComponent(".background"), image = folder.appendingPathComponent("picture.tiff")
do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // One file with the normal and the Retina size
    guard let data = NSBitmapImageRep.representationOfImageReps(in: [picture(scale: 1), picture(scale: 2)], using: .tiff,
                                                               properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue])
    else { fail("Can't make the picture") }
    try data.write(to: image)
} catch { fail("Can't write to \(volume.path): \(error.localizedDescription)") }

/// Finder only finds the picture through an old-style alias, which Swift can't make directly.
func alias(to url: URL) -> Data {
    typealias Make = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>, UInt32, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<UInt8>?) -> Int32
    typealias Size = @convention(c) (OpaquePointer) -> Int
    let library = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)
    guard let make = dlsym(library, "FSNewAliasFromPath"), let measure = dlsym(library, "GetAliasSize") else { fail("macOS can't make aliases any more") }
    var handle: OpaquePointer?
    guard unsafeBitCast(make, to: Make.self)(nil, url.path, 0, &handle, nil) == 0, let handle else { fail("Can't make an alias to \(url.path)") }
    let bytes = UnsafePointer<UnsafeRawPointer>(handle).pointee
    return Data(bytes: bytes, count: unsafeBitCast(measure, to: Size.self)(handle))
}

// MARK: .DS_Store

extension Data {
    mutating func add(_ number: Int) { Swift.withUnsafeBytes(of: UInt32(number).bigEndian) { append(contentsOf: $0) } }
    func padded(to count: Int) -> Data {
        guard self.count <= count else { fail("The layout is too big for one block") }
        return self + Data(count: count - self.count)
    }
}

func record(_ name: String, _ key: String, _ type: String, _ value: Data) -> Data {
    var data = Data()
    data.add(name.utf16.count)
    data.append(name.data(using: .utf16BigEndian)!)
    data.append(Data((key + type).utf8))
    if type == "blob" { data.add(value.count) }
    return data + value
}

func plist(_ values: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) }

func place(_ name: String, _ x: Int, _ y: Int) -> Data {
    var data = Data()
    for number in [x, y, 0xFFFF_FFFF, 0xFFFF_0000] { data.add(number) }
    return record(name, "Iloc", "blob", data)
}

let titleBar = 28
let records = [ // sorted by name, then key
    record(".", "bwsp", "blob", plist([
        "WindowBounds": "{{300, 300}, {\(Int(size.width)), \(Int(size.height) + titleBar)}}", "ShowSidebar": false, "ShowToolbar": false,
        "ShowStatusBar": false, "ShowPathbar": false, "ShowTabView": false, "ContainerShowSidebar": false,
    ])),
    record(".", "icvp", "blob", plist([
        "viewOptionsVersion": 1, "backgroundType": 2, "backgroundImageAlias": alias(to: image),
        "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
        "iconSize": 128.0, "textSize": 13.0, "labelOnBottom": true, "arrangeBy": "none", "showIconPreview": true, "showItemInfo": false,
        "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
    ])),
    record(".", "vSrn", "long", Data([0, 0, 0, 1])),
    place("Applications", folderX, iconY),
    place("MacRAR.app", appX, iconY),
]

// The file is a small file system of its own, with blocks whose sizes are powers of two. This one has three:
// the list of blocks, a header, and a single node with every record.
let listAt = 2048, headerAt = 32, nodeAt = 4096
var node = Data(), header = Data(), list = Data(), file = Data()
node.add(0); node.add(records.count) // no further nodes
records.forEach { node.append($0) }
for number in [2, 0, records.count, 1, 4096] { header.add(number) } // the node is block 2
list.add(3); list.add(0)
for number in [listAt | 11, headerAt | 5, nodeAt | 12] { list.add(number) } // where each block is, and its size as a power of two
list.append(Data(count: (256 - 3) * 4))
list.add(1); list.append(4); list.append(Data("DSDB".utf8)); list.add(1) // the header is block 1
for power in 0..<32 { // the unused space, up to 2 GB
    guard (6...10).contains(power) || (13...30).contains(power) else { list.add(0); continue }
    list.add(1); list.add(1 << power)
}
file.add(1); file.append(Data("Bud1".utf8))
for number in [listAt, 2048, listAt, 0x100C, 0x87, 0x200B, 0] { file.add(number) }
file = file.padded(to: 4 + headerAt) + header.padded(to: listAt - headerAt) + list.padded(to: 2048) + node.padded(to: 4096)
do { try file.write(to: volume.appendingPathComponent(".DS_Store")) } catch { fail("Can't write the layout: \(error.localizedDescription)") }
