import AppKit

let canvasSize: CGFloat = 1024
let projectDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let outputDirectory = projectDirectory
    .appendingPathComponent("Expenses", isDirectory: true)
    .appendingPathComponent("Assets.xcassets", isDirectory: true)
    .appendingPathComponent("AppIcon.appiconset", isDirectory: true)

func roundedRect(_ rect: NSRect, radius: CGFloat, fill: NSColor) {
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    fill.setFill()
    path.fill()
}

func drawIcon() {
    let fullRect = NSRect(x: 0, y: 0, width: canvasSize, height: canvasSize)
    let backgroundGradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.92, alpha: 1),
        NSColor(calibratedRed: 0.91, green: 0.90, blue: 0.86, alpha: 1)
    ])!
    backgroundGradient.draw(in: fullRect, angle: -90)

    let shadow = NSShadow()
    shadow.shadowColor = NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.19, alpha: 0.16)
    shadow.shadowBlurRadius = 42
    shadow.shadowOffset = CGSize(width: 0, height: -10)
    shadow.set()

    let glyphRect = NSRect(x: 92, y: 92, width: 840, height: 840)
    let glyphPath = NSBezierPath(roundedRect: glyphRect, xRadius: 220, yRadius: 220)
    NSColor(calibratedRed: 0.13, green: 0.16, blue: 0.20, alpha: 1).setFill()
    glyphPath.fill()

    shadow.shadowColor = nil
    shadow.set()

    NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.06).setStroke()
    glyphPath.lineWidth = 2
    glyphPath.stroke()

    let detailColor = NSColor(calibratedRed: 0.95, green: 0.95, blue: 0.92, alpha: 1)
    let accentColor = NSColor(calibratedRed: 0.54, green: 0.48, blue: 0.93, alpha: 1)

    roundedRect(NSRect(x: 212, y: 734, width: 600, height: 34), radius: 17, fill: detailColor.withAlphaComponent(0.15))
    roundedRect(NSRect(x: 212, y: 670, width: 382, height: 30), radius: 15, fill: detailColor.withAlphaComponent(0.11))

    roundedRect(NSRect(x: 238, y: 252, width: 132, height: 338), radius: 66, fill: detailColor)
    roundedRect(NSRect(x: 420, y: 252, width: 132, height: 460), radius: 66, fill: detailColor)
    roundedRect(NSRect(x: 602, y: 252, width: 132, height: 248), radius: 66, fill: accentColor)

    let baseLine = NSBezierPath()
    baseLine.move(to: CGPoint(x: 212, y: 206))
    baseLine.line(to: CGPoint(x: 812, y: 206))
    baseLine.lineCapStyle = .round
    baseLine.lineWidth = 26
    detailColor.withAlphaComponent(0.16).setStroke()
    baseLine.stroke()
}

func pngData(size: Int) -> Data {
    let bytesPerRow = size * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * size)
    guard let bitmapContext = CGContext(
        data: &pixels,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else {
        fatalError("Failed to create \(size)x\(size) bitmap")
    }

    let context = NSGraphicsContext(cgContext: bitmapContext, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let scale = CGFloat(size) / canvasSize
    bitmapContext.scaleBy(x: scale, y: scale)
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()

    guard let image = bitmapContext.makeImage() else {
        fatalError("Failed to render \(size)x\(size) bitmap")
    }

    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode \(size)x\(size) PNG")
    }

    return data
}

let icons: [(size: Int, name: String)] = [
    (1024, "appicon-1024.png"),
    (40, "appicon-20@2x.png"),
    (60, "appicon-20@3x.png"),
    (58, "appicon-29@2x.png"),
    (87, "appicon-29@3x.png"),
    (80, "appicon-40@2x.png"),
    (120, "appicon-40@3x.png"),
    (120, "appicon-60@2x.png"),
    (180, "appicon-60@3x.png"),
    (20, "appicon-20@1x~ipad.png"),
    (40, "appicon-20@2x~ipad.png"),
    (29, "appicon-29@1x~ipad.png"),
    (58, "appicon-29@2x~ipad.png"),
    (40, "appicon-40@1x~ipad.png"),
    (80, "appicon-40@2x~ipad.png"),
    (76, "appicon-76@1x~ipad.png"),
    (152, "appicon-76@2x~ipad.png"),
    (167, "appicon-83.5@2x~ipad.png")
]

for icon in icons {
    let url = outputDirectory.appendingPathComponent(icon.name)
    try pngData(size: icon.size).write(to: url, options: .atomic)
}

print("Generated opaque app icons in \(outputDirectory.path)")
