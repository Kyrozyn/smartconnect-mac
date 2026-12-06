import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders macOS Dock-ready squircle icons with a smartphone badge and encodes Apple `.icns` data.
public enum AppIconRenderer {
    // MARK: - CGImage Rendering

    public static func renderDefaultPhoneCGImage(pixelSize: Int) -> CGImage? {
        renderCanvas(pixelSize: pixelSize) { ctx, s in
            let squircle = squircleRect(size: s)
            drawSquircleBackground(
                in: ctx,
                rect: squircle,
                size: s,
                topColor: (0.118, 0.420, 0.945),
                bottomColor: (0.071, 0.224, 0.588)
            )
            drawPhoneGlyph(
                in: ctx,
                center: CGPoint(x: s * 0.5, y: s * 0.5),
                height: squircle.height * 0.62,
                bodyColor: CGColor(gray: 1, alpha: 0.97),
                screenTop: (0.20, 0.56, 0.98),
                screenBottom: (0.10, 0.30, 0.72)
            )
        }
    }

    public static func renderDesktopPhoneCGImage(pixelSize: Int) -> CGImage? {
        renderCanvas(pixelSize: pixelSize) { ctx, s in
            let squircle = squircleRect(size: s)
            drawSquircleBackground(
                in: ctx,
                rect: squircle,
                size: s,
                topColor: (0.145, 0.235, 0.392),
                bottomColor: (0.067, 0.118, 0.224)
            )
            drawDesktopGlyph(in: ctx, squircle: squircle)
            drawPhoneBadge(in: ctx, squircle: squircle, size: s)
        }
    }

    public static func renderPhoneBadgedCGImage(base: CGImage?, pixelSize: Int) -> CGImage? {
        renderCanvas(pixelSize: pixelSize) { ctx, s in
            let squircle = squircleRect(size: s)
            if let base {
                drawClippedSquircleImage(base, in: ctx, rect: squircle, size: s)
            } else {
                drawSquircleBackground(
                    in: ctx,
                    rect: squircle,
                    size: s,
                    topColor: (0.22, 0.33, 0.50),
                    bottomColor: (0.12, 0.19, 0.33)
                )
                drawAppGridGlyph(in: ctx, squircle: squircle)
            }
            drawPhoneBadge(in: ctx, squircle: squircle, size: s)
        }
    }

    // MARK: - ICNS Encoding

    public static func encodeICNS(cgImageProvider: (Int) -> CGImage?) -> Data? {
        let specs: [(size: Int, tag: String)] = [
            (16, "icp4"),
            (32, "icp5"),
            (64, "icp6"),
            (128, "ic07"),
            (256, "ic08"),
            (512, "ic09"),
            (1024, "ic10"),
            (32, "ic11"),
            (64, "ic12"),
            (256, "ic13"),
            (512, "ic14"),
        ]

        var cachedPNGBySize: [Int: Data] = [:]
        var chunks = Data()
        for spec in specs {
            let pngData: Data
            if let existing = cachedPNGBySize[spec.size] {
                pngData = existing
            } else if let image = cgImageProvider(spec.size),
                      let encoded = encodePNG(image)
            {
                cachedPNGBySize[spec.size] = encoded
                pngData = encoded
            } else {
                continue
            }

            let chunkLength = UInt32(8 + pngData.count)
            chunks.append(contentsOf: spec.tag.utf8)
            appendBigEndian(chunkLength, to: &chunks)
            chunks.append(pngData)
        }

        guard !chunks.isEmpty else { return nil }

        var container = Data(capacity: 8 + chunks.count)
        container.append(contentsOf: "icns".utf8)
        appendBigEndian(UInt32(8 + chunks.count), to: &container)
        container.append(chunks)
        return container
    }

    public static func loadCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public static func phoneBadgedPNGData(fromIconURL url: URL?, pixelSize: Int = 256) -> Data? {
        let base = url.flatMap { loadCGImage(from: $0) }
        guard let image = renderPhoneBadgedCGImage(base: base, pixelSize: pixelSize) else { return nil }
        return encodePNG(image)
    }

    public static func defaultPhoneICNSData() -> Data? {
        encodeICNS { renderDefaultPhoneCGImage(pixelSize: $0) }
    }

    public static func desktopPhoneICNSData() -> Data? {
        encodeICNS { renderDesktopPhoneCGImage(pixelSize: $0) }
    }

    public static func phoneBadgedICNSData(base: CGImage?) -> Data? {
        encodeICNS { renderPhoneBadgedCGImage(base: base, pixelSize: $0) }
    }

    // MARK: - NSImage Helpers

    @MainActor
    public static func defaultPhoneNSImage(pointSize: CGFloat = 256) -> NSImage {
        let px = Int((pointSize * 2).rounded())
        guard let cg = renderDefaultPhoneCGImage(pixelSize: px) else {
            return NSImage(size: NSSize(width: pointSize, height: pointSize))
        }
        return NSImage(cgImage: cg, size: NSSize(width: pointSize, height: pointSize))
    }

    @MainActor
    public static func desktopPhoneNSImage(pointSize: CGFloat = 256) -> NSImage {
        let px = Int((pointSize * 2).rounded())
        guard let cg = renderDesktopPhoneCGImage(pixelSize: px) else {
            return defaultPhoneNSImage(pointSize: pointSize)
        }
        return NSImage(cgImage: cg, size: NSSize(width: pointSize, height: pointSize))
    }

    @MainActor
    public static func phoneBadgedNSImage(base: NSImage?, pointSize: CGFloat = 256) -> NSImage {
        let px = Int((pointSize * 2).rounded())
        let baseCG = cgImage(from: base)
        guard let cg = renderPhoneBadgedCGImage(base: baseCG, pixelSize: px) else {
            return defaultPhoneNSImage(pointSize: pointSize)
        }
        return NSImage(cgImage: cg, size: NSSize(width: pointSize, height: pointSize))
    }

    @MainActor
    public static func cgImage(from image: NSImage?) -> CGImage? {
        guard let image else { return nil }
        var rect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    // MARK: - Drawing Primitives

    private static func renderCanvas(pixelSize: Int, draw: (CGContext, CGFloat) -> Void) -> CGImage? {
        guard pixelSize > 0 else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        draw(ctx, CGFloat(pixelSize))
        return ctx.makeImage()
    }

    private static func squircleRect(size: CGFloat) -> CGRect {
        let inset = size * 0.098
        return CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    }

    private static func squirclePath(rect: CGRect, size: CGFloat) -> CGPath {
        let radius = size * 0.181
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func drawSquircleShadow(in ctx: CGContext, path: CGPath, size: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -size * 0.018),
            blur: size * 0.036,
            color: CGColor(gray: 0, alpha: 0.34)
        )
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawSquircleBackground(
        in ctx: CGContext,
        rect: CGRect,
        size: CGFloat,
        topColor: (CGFloat, CGFloat, CGFloat),
        bottomColor: (CGFloat, CGFloat, CGFloat)
    ) {
        let path = squirclePath(rect: rect, size: size)
        drawSquircleShadow(in: ctx, path: path, size: size)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let colors = [
            CGColor(red: topColor.0, green: topColor.1, blue: topColor.2, alpha: 1),
            CGColor(red: bottomColor.0, green: bottomColor.1, blue: bottomColor.2, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: []
            )
        }

        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
        ctx.setLineWidth(max(1, size * 0.012))
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawClippedSquircleImage(_ image: CGImage, in ctx: CGContext, rect: CGRect, size: CGFloat) {
        let path = squirclePath(rect: rect, size: size)
        drawSquircleShadow(in: ctx, path: path, size: size)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // Neutral backing avoids dark fringes on partially transparent source icons.
        ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        ctx.fill(rect)

        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        if imgW > 0, imgH > 0 {
            let scale = max(rect.width / imgW, rect.height / imgH)
            let drawW = imgW * scale
            let drawH = imgH * scale
            let drawRect = CGRect(
                x: rect.midX - drawW * 0.5,
                y: rect.midY - drawH * 0.5,
                width: drawW,
                height: drawH
            )
            ctx.draw(image, in: drawRect)
        } else {
            ctx.draw(image, in: rect)
        }
        ctx.restoreGState()
    }

    private static func drawPhoneGlyph(
        in ctx: CGContext,
        center: CGPoint,
        height: CGFloat,
        bodyColor: CGColor,
        screenTop: (CGFloat, CGFloat, CGFloat),
        screenBottom: (CGFloat, CGFloat, CGFloat)
    ) {
        let bodyW = height * 0.54
        let bodyRect = CGRect(
            x: center.x - bodyW * 0.5,
            y: center.y - height * 0.5,
            width: bodyW,
            height: height
        )
        let bodyRadius = bodyW * 0.20
        let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(bodyColor)
        ctx.addPath(bodyPath)
        ctx.fillPath()

        let bezelX = bodyW * 0.11
        let bezelY = height * 0.085
        let screenRect = CGRect(
            x: bodyRect.minX + bezelX,
            y: bodyRect.minY + bezelY,
            width: bodyRect.width - bezelX * 2,
            height: bodyRect.height - bezelY * 2
        )
        let screenRadius = max(2, bodyRadius * 0.55)
        let screenPath = CGPath(
            roundedRect: screenRect,
            cornerWidth: screenRadius,
            cornerHeight: screenRadius,
            transform: nil
        )

        ctx.saveGState()
        ctx.addPath(screenPath)
        ctx.clip()
        let screenColors = [
            CGColor(red: screenTop.0, green: screenTop.1, blue: screenTop.2, alpha: 1),
            CGColor(red: screenBottom.0, green: screenBottom.1, blue: screenBottom.2, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: screenColors,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: screenRect.midX, y: screenRect.maxY),
                end: CGPoint(x: screenRect.midX, y: screenRect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Top speaker pill and bottom home bar inside the screen cutout.
        let speakerW = screenRect.width * 0.34
        let speakerH = max(1.5, height * 0.028)
        let speakerRect = CGRect(
            x: screenRect.midX - speakerW * 0.5,
            y: screenRect.maxY - speakerH * 2.2,
            width: speakerW,
            height: speakerH
        )
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.72))
        ctx.addPath(CGPath(
            roundedRect: speakerRect,
            cornerWidth: speakerH * 0.5,
            cornerHeight: speakerH * 0.5,
            transform: nil
        ))
        ctx.fillPath()

        let barW = screenRect.width * 0.42
        let barH = max(1.5, height * 0.028)
        let barRect = CGRect(
            x: screenRect.midX - barW * 0.5,
            y: screenRect.minY + barH * 1.4,
            width: barW,
            height: barH
        )
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
        ctx.addPath(CGPath(
            roundedRect: barRect,
            cornerWidth: barH * 0.5,
            cornerHeight: barH * 0.5,
            transform: nil
        ))
        ctx.fillPath()

        ctx.restoreGState()
    }

    private static func drawDesktopGlyph(in ctx: CGContext, squircle: CGRect) {
        let monitorW = squircle.width * 0.62
        let monitorH = squircle.height * 0.44
        let monitorRect = CGRect(
            x: squircle.midX - monitorW * 0.5,
            y: squircle.midY - monitorH * 0.35,
            width: monitorW,
            height: monitorH
        )
        let corner = monitorH * 0.14
        let bezelPath = CGPath(roundedRect: monitorRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.95))
        ctx.addPath(bezelPath)
        ctx.fillPath()

        let inset = monitorH * 0.12
        let innerRect = monitorRect.insetBy(dx: inset, dy: inset)
        ctx.setFillColor(CGColor(red: 0.12, green: 0.25, blue: 0.48, alpha: 1))
        ctx.addPath(CGPath(
            roundedRect: innerRect,
            cornerWidth: max(2, corner * 0.5),
            cornerHeight: max(2, corner * 0.5),
            transform: nil
        ))
        ctx.fillPath()

        let standW = monitorW * 0.22
        let standH = squircle.height * 0.09
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.95))
        ctx.fill(CGRect(x: squircle.midX - standW * 0.5, y: monitorRect.minY - standH, width: standW, height: standH))

        let baseW = monitorW * 0.44
        let baseH = max(2, squircle.height * 0.04)
        let baseRect = CGRect(x: squircle.midX - baseW * 0.5, y: monitorRect.minY - standH - baseH, width: baseW, height: baseH)
        ctx.addPath(CGPath(
            roundedRect: baseRect,
            cornerWidth: baseH * 0.5,
            cornerHeight: baseH * 0.5,
            transform: nil
        ))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawAppGridGlyph(in ctx: CGContext, squircle: CGRect) {
        let gridSize = squircle.width * 0.46
        let tile = gridSize * 0.42
        let gap = gridSize - tile * 2
        let originX = squircle.midX - gridSize * 0.5
        let originY = squircle.midY - gridSize * 0.5
        let r = tile * 0.24

        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.90))
        for row in 0..<2 {
            for col in 0..<2 {
                let rect = CGRect(
                    x: originX + CGFloat(col) * (tile + gap),
                    y: originY + CGFloat(row) * (tile + gap),
                    width: tile,
                    height: tile
                )
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
                ctx.fillPath()
            }
        }
        ctx.restoreGState()
    }

    private static func drawPhoneBadge(in ctx: CGContext, squircle: CGRect, size: CGFloat) {
        let badgeDiameter = size * 0.36
        let badgeCenter = CGPoint(
            x: min(size - badgeDiameter * 0.52, squircle.maxX - badgeDiameter * 0.32),
            y: max(badgeDiameter * 0.52, squircle.minY + badgeDiameter * 0.32)
        )
        let badgeRect = CGRect(
            x: badgeCenter.x - badgeDiameter * 0.5,
            y: badgeCenter.y - badgeDiameter * 0.5,
            width: badgeDiameter,
            height: badgeDiameter
        )
        let ringWidth = max(2, size * 0.028)
        let badgePath = CGPath(ellipseIn: badgeRect, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -size * 0.012),
            blur: size * 0.024,
            color: CGColor(gray: 0, alpha: 0.45)
        )
        ctx.setFillColor(CGColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 1))
        ctx.addPath(badgePath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(badgePath)
        ctx.clip()
        let badgeColors = [
            CGColor(red: 0.114, green: 0.306, blue: 0.847, alpha: 1),
            CGColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: badgeColors,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
                end: CGPoint(x: badgeRect.midX, y: badgeRect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.98))
        ctx.setLineWidth(ringWidth)
        ctx.addPath(badgePath)
        ctx.strokePath()
        ctx.restoreGState()

        drawPhoneGlyph(
            in: ctx,
            center: badgeCenter,
            height: badgeDiameter * 0.56,
            bodyColor: CGColor(gray: 1, alpha: 0.98),
            screenTop: (0.20, 0.56, 0.98),
            screenBottom: (0.08, 0.24, 0.62)
        )
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
