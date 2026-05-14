// Generate a 1024x1024 placeholder app icon and write it to the path
// given as argv[1]. Functional placeholder for TestFlight; replace with a
// real design before App Store submission.
//
// Usage:
//   swift scripts/gen-placeholder-icon.swift \
//     SSHClient/SSHClient/Assets.xcassets/AppIcon.appiconset/icon-1024.png
//
// Output: dark slate gradient + centered ">_" terminal mark in white.

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size: CGFloat = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: Int(size),
    height: Int(size),
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("could not create context\n", stderr)
    exit(1)
}

// Background: square — iOS clips to its rounded corners; full-bleed art
// matches Apple's expectation. Dark slate with a subtle vertical gradient
// so it doesn't look totally flat.
let top = CGColor(red: 0.12, green: 0.16, blue: 0.22, alpha: 1)
let bottom = CGColor(red: 0.04, green: 0.06, blue: 0.10, alpha: 1)
guard let gradient = CGGradient(colorsSpace: cs, colors: [top, bottom] as CFArray, locations: [0, 1]) else {
    fputs("could not make gradient\n", stderr); exit(1)
}
ctx.drawLinearGradient(
    gradient,
    start: CGPoint(x: size / 2, y: size),
    end: CGPoint(x: size / 2, y: 0),
    options: []
)

// ">_" mark in a monospaced bold face. Slight tracking, baseline-centered.
let glyphText = ">_"
let font = CTFontCreateWithName("Menlo-Bold" as CFString, 520, nil)
let attrs: [CFString: Any] = [
    kCTFontAttributeName: font,
    kCTForegroundColorAttributeName: CGColor(red: 0.85, green: 0.95, blue: 1.0, alpha: 1.0),
]
let attrString = CFAttributedStringCreate(nil, glyphText as CFString, attrs as CFDictionary)!
let line = CTLineCreateWithAttributedString(attrString)
let bounds = CTLineGetImageBounds(line, ctx)
let drawX = (size - bounds.width) / 2 - bounds.origin.x
let drawY = (size - bounds.height) / 2 - bounds.origin.y
ctx.textPosition = CGPoint(x: drawX, y: drawY)
CTLineDraw(line, ctx)

guard let cgImage = ctx.makeImage() else { fputs("no image\n", stderr); exit(1) }
let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("destination failed\n", stderr); exit(1)
}
CGImageDestinationAddImage(dest, cgImage, nil)
guard CGImageDestinationFinalize(dest) else { fputs("finalize failed\n", stderr); exit(1) }
print("wrote \(outURL.path)")
