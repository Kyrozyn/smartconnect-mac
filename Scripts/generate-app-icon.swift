#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-app-icon.swift <output.icns>\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

func renderPhoneIcon(pixelSize: Int) -> CGImage? {
    let s = CGFloat(pixelSize)
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * 0.098
    let squircle = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.181
    let squirclePath = CGPath(roundedRect: squircle, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.036, color: CGColor(gray: 0, alpha: 0.34))
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    ctx.addPath(squirclePath)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()
    let bgColors = [
        CGColor(red: 0.118, green: 0.420, blue: 0.945, alpha: 1),
        CGColor(red: 0.071, green: 0.224, blue: 0.588, alpha: 1),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: squircle.midX, y: squircle.maxY),
                               end: CGPoint(x: squircle.midX, y: squircle.minY), options: [])
    }
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.addPath(squirclePath)
    ctx.strokePath()
    ctx.restoreGState()

    let phoneH = squircle.height * 0.62
    let phoneW = phoneH * 0.54
    let bodyRect = CGRect(x: s * 0.5 - phoneW * 0.5, y: s * 0.5 - phoneH * 0.5, width: phoneW, height: phoneH)
    let bodyR = phoneW * 0.20
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.97))
    ctx.addPath(CGPath(roundedRect: bodyRect, cornerWidth: bodyR, cornerHeight: bodyR, transform: nil))
    ctx.fillPath()

    let screenRect = bodyRect.insetBy(dx: phoneW * 0.11, dy: phoneH * 0.085)
    let screenR = max(2, bodyR * 0.55)
    let screenPath = CGPath(roundedRect: screenRect, cornerWidth: screenR, cornerHeight: screenR, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let screenColors = [
        CGColor(red: 0.20, green: 0.56, blue: 0.98, alpha: 1),
        CGColor(red: 0.10, green: 0.30, blue: 0.72, alpha: 1),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: screenColors, locations: [0, 1]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: screenRect.midX, y: screenRect.maxY),
                               end: CGPoint(x: screenRect.midX, y: screenRect.minY), options: [])
    }
    ctx.restoreGState()

    let speakerW = screenRect.width * 0.34
    let speakerH = max(1.5, phoneH * 0.028)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.72))
    ctx.addPath(CGPath(
        roundedRect: CGRect(x: screenRect.midX - speakerW * 0.5, y: screenRect.maxY - speakerH * 2.2,
                            width: speakerW, height: speakerH),
        cornerWidth: speakerH * 0.5, cornerHeight: speakerH * 0.5, transform: nil
    ))
    ctx.fillPath()

    let barW = screenRect.width * 0.42
    let barH = max(1.5, phoneH * 0.028)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
    ctx.addPath(CGPath(
        roundedRect: CGRect(x: screenRect.midX - barW * 0.5, y: screenRect.minY + barH * 1.4,
                            width: barW, height: barH),
        cornerWidth: barH * 0.5, cornerHeight: barH * 0.5, transform: nil
    ))
    ctx.fillPath()

    return ctx.makeImage()
}

func appendBE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

let specs: [(Int, String)] = [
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

var cachedPNG: [Int: Data] = [:]
var chunks = Data()
for (size, tag) in specs {
    let pngData: Data
    if let existing = cachedPNG[size] {
        pngData = existing
    } else {
        guard let img = renderPhoneIcon(pixelSize: size) else { continue }
        let png = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { continue }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { continue }
        pngData = png as Data
        cachedPNG[size] = pngData
    }
    chunks.append(contentsOf: tag.utf8)
    appendBE(UInt32(8 + pngData.count), to: &chunks)
    chunks.append(pngData)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBE(UInt32(8 + chunks.count), to: &icns)
icns.append(chunks)

try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outputURL, options: .atomic)
print("Generated \(outputURL.path) (\(icns.count) bytes)")
