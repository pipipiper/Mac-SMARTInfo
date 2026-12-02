#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_icns_path>\n", stderr)
    exit(1)
}

let outputIcnsURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outputIcnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    // macOS squircle-like rounded rect inset
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Deep slate-blue tech gradient background
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    let colors = [
        CGColor(red: 0.07, green: 0.12, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.09, green: 0.24, blue: 0.46, alpha: 1.0),
        CGColor(red: 0.05, green: 0.16, blue: 0.32, alpha: 1.0)
    ] as CFArray
    let space = CGColorSpaceCreateDeviceRGB()
    if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0.0, 0.52, 1.0]) {
        cg.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Subtle top highlight glow
    let glowColors = [
        CGColor(red: 0.24, green: 0.80, blue: 0.68, alpha: 0.28),
        CGColor(red: 0.24, green: 0.80, blue: 0.68, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: space, colors: glowColors, locations: [0.0, 1.0]) {
        cg.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.62),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.62),
            endRadius: s * 0.46,
            options: []
        )
    }
    cg.restoreGState()

    // Subtle inner border
    cg.saveGState()
    cg.addPath(bgPath)
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    cg.setLineWidth(max(1, s * 0.014))
    cg.strokePath()
    cg.restoreGState()

    // Outer Health Ring Track
    let center = CGPoint(x: s * 0.5, y: s * 0.52)
    let ringRadius = s * 0.275
    let ringWidth = s * 0.058

    cg.saveGState()
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    cg.setLineWidth(ringWidth)
    cg.addArc(center: center, radius: ringRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    cg.strokePath()
    cg.restoreGState()

    // Active Health Arc (Emerald -> Cyan)
    cg.saveGState()
    cg.setLineWidth(ringWidth)
    cg.setLineCap(.round)
    cg.setStrokeColor(CGColor(red: 0.18, green: 0.86, blue: 0.58, alpha: 1.0))
    cg.addArc(
        center: center,
        radius: ringRadius,
        startAngle: .pi * 0.5,
        endAngle: .pi * 0.5 - .pi * 1.65,
        clockwise: true
    )
    cg.strokePath()
    cg.restoreGState()

    // Pulse / Heartbeat Waveform inside the ring
    cg.saveGState()
    let pulse = CGMutablePath()
    let yBase = center.y
    let w = ringRadius * 1.15
    let x0 = center.x - w * 0.5
    pulse.move(to: CGPoint(x: x0, y: yBase))
    pulse.addLine(to: CGPoint(x: x0 + w * 0.24, y: yBase))
    pulse.addLine(to: CGPoint(x: x0 + w * 0.36, y: yBase + w * 0.26))
    pulse.addLine(to: CGPoint(x: x0 + w * 0.50, y: yBase - w * 0.28))
    pulse.addLine(to: CGPoint(x: x0 + w * 0.64, y: yBase + w * 0.16))
    pulse.addLine(to: CGPoint(x: x0 + w * 0.74, y: yBase))
    pulse.addLine(to: CGPoint(x: x0 + w, y: yBase))

    cg.addPath(pulse)
    cg.setStrokeColor(CGColor(red: 0.94, green: 0.99, blue: 1.0, alpha: 0.96))
    cg.setLineWidth(max(1.5, s * 0.036))
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.strokePath()
    cg.restoreGState()

    // Bottom stylized drive bar
    let barW = s * 0.42
    let barH = s * 0.065
    let barRect = CGRect(x: (s - barW) / 2, y: s * 0.155, width: barW, height: barH)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil)
    cg.saveGState()
    cg.addPath(barPath)
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    cg.fillPath()

    // Status LED dot on drive bar
    let dotR = barH * 0.26
    let dotRect = CGRect(x: barRect.maxX - barH * 0.75, y: barRect.midY - dotR, width: dotR * 2, height: dotR * 2)
    cg.setFillColor(CGColor(red: 0.22, green: 0.92, blue: 0.60, alpha: 1.0))
    cg.fillEllipse(in: dotRect)
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let icnsChunks: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

var body = Data()
for (ostype, px) in icnsChunks {
    guard let png = renderIcon(size: px) else { continue }
    body.append(contentsOf: ostype.utf8)
    var chunkLen = UInt32(8 + png.count).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icnsData = Data()
icnsData.append(contentsOf: "icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icnsData.append(contentsOf: $0) }
icnsData.append(body)

try icnsData.write(to: outputIcnsURL)
print("Generated \(outputIcnsURL.path) (\(icnsData.count) bytes)")
