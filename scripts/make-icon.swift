// Draws the app icon at every size: swift scripts/make-icon.swift
// Same shapes and colours as the Android controller's icon, on a macOS rounded square.
import AppKit

let folder = URL(filePath: "DJMac/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func color(_ hex: Int) -> CGColor {
    CGColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
}

func draw(_ pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: Double(pixels) / 1024, y: Double(pixels) / 1024)
    let square = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * Double(pixels) / 1024), blur: 24 * Double(pixels) / 1024,
                color: CGColor(gray: 0, alpha: 0.4))
    c.addPath(square); c.setFillColor(color(0x121214)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(square); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [color(0x2A2A2F), color(0x121214)] as CFArray, locations: nil)!,
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.restoreGState()

    // Android's 108-unit drawing, centred and with y pointing down.
    c.translateBy(x: 512, y: 512)
    c.scaleBy(x: 9.8, y: -9.8)
    c.translateBy(x: -54, y: -61.5)
    for (x, hex) in [(36.0, 0xFF9E33), (72.0, 0x40C7F2)] {
        c.setFillColor(color(hex))
        c.addEllipse(in: CGRect(x: x - 16, y: 38, width: 32, height: 32))
        c.addEllipse(in: CGRect(x: x - 5, y: 49, width: 10, height: 10))
        c.fillPath(using: .evenOdd)
    }
    c.setFillColor(color(0xCCCCD1))
    c.fill([CGRect(x: 34, y: 78, width: 40, height: 3), CGRect(x: 50, y: 74, width: 8, height: 11)])
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)\(scale == 2 ? "@2x" : "").png"
        try draw(size * scale).write(to: folder.appending(path: name))
        images.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
    }
}
let info: [String: Any] = ["author": "xcode", "version": 1]
for (path, object) in [("Contents.json", ["images": images, "info": info]), ("../Contents.json", ["info": info])] as [(String, [String: Any])] {
    try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: folder.appending(path: path))
}
