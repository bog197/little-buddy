import AppKit
import CoreGraphics
import Foundation

// Usage: swift generate_icon.swift <output_iconset_dir> [optional_preview_png]
let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift generate_icon.swift <output_iconset_dir> [preview.png]\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: args[1], isDirectory: true)
let previewURL = args.count >= 3 ? URL(fileURLWithPath: args[2]) : nil

func makeContinuousRoundedRectPath(_ rect: CGRect, radius r: CGFloat) -> CGPath {
    // Classic smooth rounded rect approximating macOS Big Sur–Sequoia squircle
    let p = CGMutablePath()
    let x = rect.minX, y = rect.minY, w = rect.width, h = rect.height
    let c = min(r, min(w, h) * 0.5)
    let k: CGFloat = 0.55228475 // standard circle bezier factor
    let s = c * 1.16            // slightly flatter continuous curve shoulder
    let ctrl = c * 0.36

    p.move(to: CGPoint(x: x + s, y: y))
    p.addLine(to: CGPoint(x: x + w - s, y: y))
    p.addCurve(to: CGPoint(x: x + w, y: y + s),
               control1: CGPoint(x: x + w - s + s * k, y: y),
               control2: CGPoint(x: x + w, y: y + ctrl))
    p.addLine(to: CGPoint(x: x + w, y: y + h - s))
    p.addCurve(to: CGPoint(x: x + w - s, y: y + h),
               control1: CGPoint(x: x + w, y: y + h - ctrl),
               control2: CGPoint(x: x + w - s + s * k, y: y + h))
    p.addLine(to: CGPoint(x: x + s, y: y + h))
    p.addCurve(to: CGPoint(x: x, y: y + h - s),
               control1: CGPoint(x: x + s - s * k, y: y + h),
               control2: CGPoint(x: x, y: y + h - ctrl))
    p.addLine(to: CGPoint(x: x, y: y + s))
    p.addCurve(to: CGPoint(x: x + s, y: y),
               control1: CGPoint(x: x, y: y + ctrl),
               control2: CGPoint(x: x + s - s * k, y: y))
    p.closeSubpath()
    return p
}

func makeSparklePath(center: CGPoint, outerRadius: CGFloat, innerRatio: CGFloat = 0.24) -> CGPath {
    let p = CGMutablePath()
    let inner = outerRadius * innerRatio
    p.move(to: CGPoint(x: center.x, y: center.y + outerRadius))
    p.addQuadCurve(to: CGPoint(x: center.x + outerRadius, y: center.y),
                   control: CGPoint(x: center.x + inner, y: center.y + inner))
    p.addQuadCurve(to: CGPoint(x: center.x, y: center.y - outerRadius),
                   control: CGPoint(x: center.x + inner, y: center.y - inner))
    p.addQuadCurve(to: CGPoint(x: center.x - outerRadius, y: center.y),
                   control: CGPoint(x: center.x - inner, y: center.y - inner))
    p.addQuadCurve(to: CGPoint(x: center.x, y: center.y + outerRadius),
                   control: CGPoint(x: center.x - inner, y: center.y + inner))
    p.closeSubpath()
    return p
}

func renderMasterIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Scale everything relative to a 1024x1024 design grid (origin bottom-left)
    let scale = s / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // 1. Background macOS squircle (824x824 centered at 512,512)
    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = makeContinuousRoundedRectPath(cardRect, radius: 186)

    // Soft outer drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 34,
        color: CGColor(srgbRed: 0.02, green: 0.08, blue: 0.14, alpha: 0.36)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.45, blue: 0.48, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for gradient, glows, and rim highlight
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Diagonal emerald-teal -> deep cyan -> rich indigo gradient
    let bgColors = [
        CGColor(srgbRed: 0.06, green: 0.72, blue: 0.62, alpha: 1.0), // bright emerald-teal (top-left)
        CGColor(srgbRed: 0.04, green: 0.50, blue: 0.66, alpha: 1.0), // deep teal-cyan (mid)
        CGColor(srgbRed: 0.12, green: 0.25, blue: 0.54, alpha: 1.0)  // rich slate-indigo (bottom-right)
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.52, 1.0])!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 110, y: 910),
        end: CGPoint(x: 910, y: 110),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle luminous radial highlight top-left
    let glowColors = [
        CGColor(srgbRed: 0.48, green: 0.98, blue: 0.85, alpha: 0.34),
        CGColor(srgbRed: 0.48, green: 0.98, blue: 0.85, alpha: 0.0)
    ] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: 270, y: 800),
        startRadius: 0,
        endCenter: CGPoint(x: 270, y: 800),
        endRadius: 520,
        options: [.drawsBeforeStartLocation]
    )

    // Subtle indigo bottom-right depth glow
    let deepGlowColors = [
        CGColor(srgbRed: 0.28, green: 0.36, blue: 0.90, alpha: 0.30),
        CGColor(srgbRed: 0.28, green: 0.36, blue: 0.90, alpha: 0.0)
    ] as CFArray
    let deepGlow = CGGradient(colorsSpace: colorSpace, colors: deepGlowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        deepGlow,
        startCenter: CGPoint(x: 780, y: 210),
        startRadius: 0,
        endCenter: CGPoint(x: 780, y: 210),
        endRadius: 430,
        options: [.drawsBeforeStartLocation]
    )

    // Subtle inner top rim highlight
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28))
    ctx.setLineWidth(6)
    ctx.strokePath()

    ctx.restoreGState()

    // 2. White speech/chat bubble card with smooth integrated rounded tail (bottom-left)
    let bubbleRect = CGRect(x: 226, y: 332, width: 556, height: 392)
    let bubblePath = CGMutablePath()
    let bx = bubbleRect.minX, by = bubbleRect.minY, bw = bubbleRect.width, bh = bubbleRect.height
    let br: CGFloat = 96

    // Start along bottom edge right of tail
    bubblePath.move(to: CGPoint(x: bx + 196, y: by))
    bubblePath.addLine(to: CGPoint(x: bx + bw - br, y: by))
    bubblePath.addArc(tangent1End: CGPoint(x: bx + bw, y: by),
                      tangent2End: CGPoint(x: bx + bw, y: by + br), radius: br)
    bubblePath.addLine(to: CGPoint(x: bx + bw, y: by + bh - br))
    bubblePath.addArc(tangent1End: CGPoint(x: bx + bw, y: by + bh),
                      tangent2End: CGPoint(x: bx + bw - br, y: by + bh), radius: br)
    bubblePath.addLine(to: CGPoint(x: bx + br, y: by + bh))
    bubblePath.addArc(tangent1End: CGPoint(x: bx, y: by + bh),
                      tangent2End: CGPoint(x: bx, y: by + bh - br), radius: br)
    bubblePath.addLine(to: CGPoint(x: bx, y: by + br))
    // Bottom-left rounded corner flowing naturally into wide smooth tail
    bubblePath.addCurve(
        to: CGPoint(x: bx + 42, y: by + 12),
        control1: CGPoint(x: bx, y: by + 54),
        control2: CGPoint(x: bx + 14, y: by + 28)
    )
    bubblePath.addCurve(
        to: CGPoint(x: bx + 16, y: by - 72),
        control1: CGPoint(x: bx + 38, y: by - 22),
        control2: CGPoint(x: bx + 20, y: by - 52)
    )
    bubblePath.addCurve(
        to: CGPoint(x: bx + 48, y: by - 82),
        control1: CGPoint(x: bx + 12, y: by - 88),
        control2: CGPoint(x: bx + 30, y: by - 94)
    )
    bubblePath.addCurve(
        to: CGPoint(x: bx + 196, y: by),
        control1: CGPoint(x: bx + 102, y: by - 52),
        control2: CGPoint(x: bx + 144, y: by)
    )
    bubblePath.closeSubpath()

    // Drop shadow for floating chat card
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: CGColor(srgbRed: 0.02, green: 0.14, blue: 0.24, alpha: 0.30)
    )
    ctx.addPath(bubblePath)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle pearlescent fill gradient on the bubble card
    ctx.saveGState()
    ctx.addPath(bubblePath)
    ctx.clip()
    let cardColors = [
        CGColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 1.0),
        CGColor(srgbRed: 0.91, green: 0.97, blue: 0.98, alpha: 1.0)
    ] as CFArray
    let cardGrad = CGGradient(colorsSpace: colorSpace, colors: cardColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        cardGrad,
        start: CGPoint(x: bx, y: by + bh),
        end: CGPoint(x: bx + bw, y: by - 60),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 3. Inside bubble: Top text line (neutral slate-teal bar)
    let line1 = CGPath(roundedRect: CGRect(x: 300, y: 576, width: 320, height: 42), cornerWidth: 21, cornerHeight: 21, transform: nil)
    ctx.addPath(line1)
    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.34, blue: 0.44, alpha: 0.22))
    ctx.fillPath()

    // 4. Inside bubble: Luminous mint-cyan text-selection highlight pill behind second line
    let highlightRect = CGRect(x: 282, y: 430, width: 382, height: 96)
    let highlightPath = CGPath(roundedRect: highlightRect, cornerWidth: 28, cornerHeight: 28, transform: nil)
    ctx.saveGState()
    ctx.addPath(highlightPath)
    ctx.clip()
    let selColors = [
        CGColor(srgbRed: 0.08, green: 0.80, blue: 0.68, alpha: 0.38),
        CGColor(srgbRed: 0.08, green: 0.62, blue: 0.86, alpha: 0.34)
    ] as CFArray
    let selGrad = CGGradient(colorsSpace: colorSpace, colors: selColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        selGrad,
        start: CGPoint(x: highlightRect.minX, y: highlightRect.maxY),
        end: CGPoint(x: highlightRect.maxX, y: highlightRect.minY),
        options: []
    )
    ctx.restoreGState()

    ctx.addPath(highlightPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.06, green: 0.68, blue: 0.64, alpha: 0.38))
    ctx.setLineWidth(4)
    ctx.strokePath()

    // Selected second text line inside the highlight pill
    let line2 = CGPath(roundedRect: CGRect(x: 304, y: 457, width: 326, height: 42), cornerWidth: 21, cornerHeight: 21, transform: nil)
    ctx.saveGState()
    ctx.addPath(line2)
    ctx.clip()
    let line2Colors = [
        CGColor(srgbRed: 0.04, green: 0.56, blue: 0.54, alpha: 0.92),
        CGColor(srgbRed: 0.07, green: 0.40, blue: 0.66, alpha: 0.92)
    ] as CFArray
    let line2Grad = CGGradient(colorsSpace: colorSpace, colors: line2Colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        line2Grad,
        start: CGPoint(x: 304, y: 499),
        end: CGPoint(x: 630, y: 457),
        options: []
    )
    ctx.restoreGState()

    // 5. Bold I-beam selection cursor overlapping right edge of selection highlight
    let cx: CGFloat = 674
    let topY: CGFloat = 570
    let botY: CGFloat = 386
    let stemW: CGFloat = 24
    let serifW: CGFloat = 86
    let serifH: CGFloat = 20

    let ibeam = CGMutablePath()
    ibeam.addRoundedRect(in: CGRect(x: cx - stemW / 2, y: botY + serifH / 2, width: stemW, height: topY - botY - serifH),
                         cornerWidth: stemW / 2, cornerHeight: stemW / 2)
    ibeam.addRoundedRect(in: CGRect(x: cx - serifW / 2, y: topY - serifH / 2, width: serifW, height: serifH),
                         cornerWidth: serifH / 2, cornerHeight: serifH / 2)
    ibeam.addRoundedRect(in: CGRect(x: cx - serifW / 2, y: botY - serifH / 2, width: serifW, height: serifH),
                         cornerWidth: serifH / 2, cornerHeight: serifH / 2)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -8),
        blur: 16,
        color: CGColor(srgbRed: 0.03, green: 0.14, blue: 0.28, alpha: 0.28)
    )
    // Crisp white halo so cursor pops cleanly against both white card and teal background
    ctx.setLineJoin(.round)
    ctx.setLineCap(.round)
    ctx.addPath(ibeam)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.setLineWidth(14)
    ctx.strokePath()
    ctx.restoreGState()

    // Deep slate-indigo fill for I-beam
    ctx.saveGState()
    let cursorFill = [
        CGColor(srgbRed: 0.06, green: 0.28, blue: 0.48, alpha: 1.0),
        CGColor(srgbRed: 0.11, green: 0.18, blue: 0.42, alpha: 1.0)
    ] as CFArray
    let cursorGrad = CGGradient(colorsSpace: colorSpace, colors: cursorFill, locations: [0.0, 1.0])!
    // Clip each rounded rect piece individually via composite stroke/fill or draw directly
    let stemPath = CGPath(roundedRect: CGRect(x: cx - stemW / 2, y: botY + 4, width: stemW, height: topY - botY - 8),
                          cornerWidth: stemW / 2, cornerHeight: stemW / 2, transform: nil)
    let topSerif = CGPath(roundedRect: CGRect(x: cx - serifW / 2, y: topY - serifH / 2, width: serifW, height: serifH),
                          cornerWidth: serifH / 2, cornerHeight: serifH / 2, transform: nil)
    let botSerif = CGPath(roundedRect: CGRect(x: cx - serifW / 2, y: botY - serifH / 2, width: serifW, height: serifH),
                          cornerWidth: serifH / 2, cornerHeight: serifH / 2, transform: nil)
    ctx.addPath(stemPath)
    ctx.addPath(topSerif)
    ctx.addPath(botSerif)
    ctx.clip()
    ctx.drawLinearGradient(
        cursorGrad,
        start: CGPoint(x: cx, y: topY + serifH),
        end: CGPoint(x: cx, y: botY - serifH),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 6. Clean 4-point AI sparkle star in upper-right corner of the card
    let sparkleCenter = CGPoint(x: 766, y: 744)
    let sparkle = makeSparklePath(center: sparkleCenter, outerRadius: 72, innerRatio: 0.24)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 20,
        color: CGColor(srgbRed: 0.04, green: 0.20, blue: 0.34, alpha: 0.34)
    )
    ctx.addPath(sparkle)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98))
    ctx.fillPath()
    ctx.restoreGState()

    // Secondary tiny sparkle accent
    let miniSparkle = makeSparklePath(center: CGPoint(x: 830, y: 668), outerRadius: 28, innerRatio: 0.25)
    ctx.addPath(miniSparkle)
    ctx.setFillColor(CGColor(srgbRed: 0.78, green: 1.0, blue: 0.96, alpha: 0.92))
    ctx.fillPath()

    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    try data.write(to: url, options: .atomic)
}

func resizeImage(_ source: CGImage, pixelSize: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    return ctx.makeImage()!
}

let fm = FileManager.default
if fm.fileExists(atPath: iconsetURL.path) {
    try fm.removeItem(at: iconsetURL)
}
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let master = renderMasterIcon(size: 1024)
if let previewURL {
    try fm.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try savePNG(master, to: previewURL)
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    let img = px == 1024 ? master : resizeImage(master, pixelSize: px)
    try savePNG(img, to: iconsetURL.appendingPathComponent(name))
}
print("Generated iconset at \(iconsetURL.path)")
