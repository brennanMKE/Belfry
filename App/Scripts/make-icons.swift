// make-icons.swift
//
// Writes the app icon sets from Artwork/AppIcon.png: AppIcon as is, AppIconBeta with an orange
// BETA band across the bottom. Run from the repo root: swift App/Scripts/make-icons.swift

import AppKit

let source = NSImage(contentsOfFile: "Artwork/AppIcon.png")!
let catalog = "App/Belfry/Assets.xcassets"
let sizes: [(points: Int, scale: Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]

func render(_ pixels: Int, beta: Bool) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = CGFloat(pixels)
    source.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    if beta {
        let band = NSRect(x: size * 0.1, y: size * 0.1, width: size * 0.8, height: size * 0.2)
        NSColor.systemOrange.setFill()
        NSBezierPath(roundedRect: band, xRadius: size * 0.05, yRadius: size * 0.05).fill()
        let font = NSFont.systemFont(ofSize: size * 0.14, weight: .heavy)
        let text = NSAttributedString(string: "BETA", attributes: [.font: font, .foregroundColor: NSColor.white])
        let bounds = text.size()
        text.draw(at: NSPoint(x: band.midX - bounds.width / 2, y: band.midY - bounds.height / 2))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, beta) in [("AppIcon", false), ("AppIconBeta", true)] {
    let folder = "\(catalog)/\(name).appiconset"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    var images: [[String: String]] = []
    for (points, scale) in sizes {
        let file = "icon_\(points)x\(points)@\(scale)x.png"
        try render(points * scale, beta: beta).write(to: URL(fileURLWithPath: "\(folder)/\(file)"))
        images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": file])
    }
    let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
    try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
        .write(to: URL(fileURLWithPath: "\(folder)/Contents.json"))
}
