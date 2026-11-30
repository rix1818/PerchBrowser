#!/usr/bin/env swift
// Regenerates the app icon:
//   PerchBrowser/AppIcon.icon   layered Icon Composer icon (macOS renders Default / Dark / Clear / Tinted from it)
//   PerchBrowser/AppIcon.icns   flat fallback, used when the layered icon cannot be compiled
//
//   swift Scripts/make-icon.swift                 # default colors
//   swift Scripts/make-icon.swift 0.55 0.25 0.95  # background R G B (0…1)
//
// To customize visually, open `PerchBrowser/AppIcon.icon` in Icon Composer
// (Xcode ▸ Open Developer Tool ▸ Icon Composer): change the fill, the glyph layer or its effects.
import AppKit

let args = CommandLine.arguments.dropFirst().compactMap(Double.init)
let (r, g, b) = args.count == 3 ? (args[0], args[1], args[2]) : (0.18, 0.42, 0.98)
let symbolName = "globe"

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let appDir = root.appendingPathComponent("PerchBrowser")
let iconDir = appDir.appendingPathComponent("AppIcon.icon")
let assetsDir = iconDir.appendingPathComponent("Assets")
let fm = FileManager.default
try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)

// MARK: Drawing helpers

func makeBitmap(_ pixels: Int) -> (NSBitmapImageRep, NSGraphicsContext) {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { fatalError("cannot create bitmap") }
    rep.size = NSSize(width: pixels, height: pixels) // 1 pt == 1 px: no implicit retina scaling
    return (rep, ctx)
}

func drawGlyph(in canvas: CGFloat) {
    let config = NSImage.SymbolConfiguration(pointSize: 560 * canvas / 1024, weight: .regular)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(config) else { fatalError("SF Symbol \(symbolName) not available") }
    let s = symbol.size
    symbol.draw(in: NSRect(x: (canvas - s.width) / 2, y: (canvas - s.height) / 2, width: s.width, height: s.height))
}

func png(_ rep: NSBitmapImageRep) -> Data {
    guard let data = rep.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
    return data
}

// MARK: 1. Layered icon (Icon Composer)

do {
    let (rep, ctx) = makeBitmap(1024)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSColor.clear.set()
    NSRect(x: 0, y: 0, width: 1024, height: 1024).fill()
    drawGlyph(in: 1024)
    NSGraphicsContext.restoreGraphicsState()
    try png(rep).write(to: assetsDir.appendingPathComponent("glyph.png"))

    // Same structure as Xcode's own "Icon Composer Icon" file template.
    let json = """
    {
      "fill" : {
        "automatic-gradient" : "extended-srgb:\(String(format: "%.5f,%.5f,%.5f", r, g, b)),1.00000"
      },
      "groups" : [
        {
          "layers" : [
            {
              "glass" : true,
              "image-name" : "glyph.png",
              "name" : "glyph"
            }
          ],
          "shadow" : {
            "kind" : "neutral",
            "opacity" : 0.5
          },
          "translucency" : {
            "enabled" : true,
            "value" : 0.5
          }
        }
      ],
      "supported-platforms" : {
        "squares" : [
          "macOS"
        ]
      }
    }
    """
    try json.write(to: iconDir.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
}

// MARK: 2. Flat fallback (.icns) in the classic macOS icon shape

func flatIcon(pixels: Int) -> Data {
    let (rep, ctx) = makeBitmap(pixels)
    let canvas = CGFloat(pixels)
    let k = canvas / 1024
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSColor.clear.set()
    NSRect(x: 0, y: 0, width: canvas, height: canvas).fill()

    let body = NSRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let path = NSBezierPath(roundedRect: body, xRadius: 185 * k, yRadius: 185 * k)

    // Soft drop shadow under the body.
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 28 * k
    shadow.shadowOffset = NSSize(width: 0, height: -12 * k)
    shadow.set()
    NSColor(red: r, green: g, blue: b, alpha: 1).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Gradient body + glyph.
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    let top = NSColor(red: min(1, r + 0.14), green: min(1, g + 0.14), blue: min(1, b + 0.10), alpha: 1)
    let bottom = NSColor(red: r * 0.82, green: g * 0.82, blue: b * 0.90, alpha: 1)
    NSGradient(starting: top, ending: bottom)?.draw(in: body, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    drawGlyph(in: canvas)
    NSGraphicsContext.restoreGraphicsState()
    return png(rep)
}

// The .icns container is trivial: 'icns' + total length, then one block per image
// (4-char type, big-endian block length, PNG data). Written by hand so no tool is required.
// type → pixel size: icp4=16 icp5=32 icp6=64 ic07=128 ic08=256 ic09=512 ic10=1024
//                    ic11=32 (16@2x) ic12=64 (32@2x) ic13=256 (128@2x) ic14=512 (256@2x)
let icnsBlocks: [(String, Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512),
]
var renders: [Int: Data] = [:]
func beBytes(_ value: Int) -> [UInt8] {
    [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
}

var body = Data()
for (type, px) in icnsBlocks {
    let image = renders[px] ?? flatIcon(pixels: px)
    renders[px] = image
    body.append(contentsOf: Array(type.utf8))
    body.append(contentsOf: beBytes(8 + image.count))
    body.append(image)
}
var file = Data()
file.append(contentsOf: Array("icns".utf8))
file.append(contentsOf: beBytes(8 + body.count))
file.append(body)

let icns = appDir.appendingPathComponent("AppIcon.icns")
try file.write(to: icns)

print("Wrote \(iconDir.path)")
print("Wrote \(icns.path)")
