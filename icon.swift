import AppKit

// Draws the Sawdust icon, a bench brush sweeping up wood dust, as a 1024 px PNG.
// Usage: swift icon.swift AppIcon.png (make-icon.sh turns it into AppIcon.icns)
// Original artwork drawn in code: no symbols, logos or marks from anyone else.

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
let space = CGColorSpaceCreateDeviceRGB()

func gradient(_ top: UInt32, _ bottom: UInt32, from: CGFloat, to: CGFloat) {
    let colors = [color(top), color(bottom)] as CFArray
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!,
                           start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: to), options: [])
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// The plate: the rounded square every Mac icon sits on, with a soft shadow under it.
let plate = rounded(CGRect(x: 100, y: 100, width: 824, height: 824), 186)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0x000000, 0.35))
ctx.addPath(plate)
ctx.setFillColor(color(0x241D19))
ctx.fillPath()
ctx.restoreGState()
ctx.addPath(plate)
ctx.clip()
gradient(0x4A3B31, 0x1D1713, from: 924, to: 100)

// The workshop floor: a lighter band the dust sits on.
ctx.saveGState()
ctx.clip(to: CGRect(x: 0, y: 100, width: 1024, height: 250))
gradient(0x3A2E26, 0x2A211B, from: 350, to: 100)
ctx.restoreGState()
ctx.setFillColor(color(0xFFFFFF, 0.06))
ctx.fill(CGRect(x: 100, y: 348, width: 824, height: 3))

// Same dust every time: a tiny fixed random number generator.
var seed: UInt64 = 20261224
func random() -> CGFloat {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return CGFloat((seed >> 33) % 100_000) / 100_000
}
let dust: [UInt32] = [0xF6C56B, 0xE9A23B, 0xFFD98A, 0xD98E2B, 0xFBE3A6, 0xC97B22]

func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ hex: UInt32) {
    ctx.setFillColor(color(hex))
    ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
}

// The pile: a mound of dust on the right, drawn back to front.
let (pileX, pileBase, pileWidth, pileHeight): (CGFloat, CGFloat, CGFloat, CGFloat) = (650, 292, 450, 260)
ctx.setFillColor(color(0x000000, 0.28))
ctx.fillEllipse(in: CGRect(x: pileX - pileWidth / 2 - 20, y: pileBase - 40, width: pileWidth + 40, height: 64))
var grains: [(CGFloat, CGFloat, CGFloat, UInt32)] = []
for _ in 0..<420 {
    let across = random() * 2 - 1
    let top = pileHeight * (1 - across * across)
    let up = random() * random()
    grains.append((pileX + across * pileWidth / 2, pileBase + up * top, 8 + random() * 12,
                   dust[Int(random() * CGFloat(dust.count)) % dust.count]))
}
for grain in grains.sorted(by: { $0.1 > $1.1 }) { dot(grain.0, grain.1, grain.2, grain.3) }

// A few grains caught mid-sweep between the brush and the pile.
for (x, y, radius, index) in [(398.0, 318.0, 12.0, 0), (352.0, 356.0, 9.0, 2), (430.0, 376.0, 8.0, 4),
                              (322.0, 308.0, 8.0, 1), (404.0, 430.0, 6.0, 2), (372.0, 402.0, 5.0, 3)] {
    dot(x, y, radius, dust[index])
}

// The brush, drawn upright around the middle of its bristle tips, then leaned over the dust.
ctx.saveGState()
ctx.translateBy(x: 296, y: 296)
ctx.rotate(by: -32 * .pi / 180)
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: color(0x000000, 0.4))
ctx.beginTransparencyLayer(auxiliaryInfo: nil)

let bristles = CGMutablePath()
bristles.move(to: CGPoint(x: -128, y: 196))
bristles.addLine(to: CGPoint(x: -152, y: 14))
bristles.addQuadCurve(to: CGPoint(x: 152, y: 14), control: CGPoint(x: 0, y: -22))
bristles.addLine(to: CGPoint(x: 128, y: 196))
bristles.closeSubpath()
ctx.addPath(bristles)
ctx.setFillColor(color(0xF4E3C1))
ctx.fillPath()
ctx.saveGState()
ctx.addPath(bristles)
ctx.clip()
ctx.setStrokeColor(color(0xCDB389))
ctx.setLineWidth(7)
for index in -3...3 {
    let x = CGFloat(index) * 38
    ctx.move(to: CGPoint(x: x * 0.86, y: 196))
    ctx.addLine(to: CGPoint(x: x, y: -10))
}
ctx.strokePath()
ctx.restoreGState()

ctx.addPath(rounded(CGRect(x: -38, y: 250, width: 76, height: 380), 38))
ctx.setFillColor(color(0xD99A52))
ctx.fillPath()
ctx.addPath(rounded(CGRect(x: -22, y: 290, width: 16, height: 300), 8))
ctx.setFillColor(color(0xF0BE7C))
ctx.fillPath()
dot(0, 574, 15, 0x2A211B)

ctx.addPath(rounded(CGRect(x: -150, y: 184, width: 300, height: 84), 26))
ctx.setFillColor(color(0xC27C3A))
ctx.fillPath()
ctx.addPath(rounded(CGRect(x: -130, y: 236, width: 260, height: 14), 7))
ctx.setFillColor(color(0xE2A866))
ctx.fillPath()

ctx.endTransparencyLayer()
ctx.restoreGState()

try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
