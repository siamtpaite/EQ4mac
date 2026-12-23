// Draws the app icon: the artwork in Resources/icon-art.png behind equalizer sliders.
// Run scripts/make_icon.sh. Layout B (default) puts the symbol behind the sliders;
// layout A puts the sliders either side of it.
import AppKit

let args = CommandLine.arguments
guard args.count >= 3 else { fatalError("usage: make_icon.swift <art.png> <output-dir> [A|B]") }
let variant = args.count > 3 ? args[3] : "B"
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func context(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat(hex >> 16 & 255) / 255,
            CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, a])!
}
func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
}

// Turns the black-on-white art into a cropped transparency mask. Only large shapes
// are kept, which drops the small stray mark beside the bottom of the symbol.
func emblemMask(_ path: String) -> CGImage {
    let src = NSImage(contentsOfFile: path)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    let w = src.width, h = src.height
    let c = context(w, h)
    c.setFillColor(rgb(0xFFFFFF)); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    c.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
    let p = c.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
    var ink = (0..<w * h).map { i -> UInt8 in
        let l = (Int(p[i * 4]) * 3 + Int(p[i * 4 + 1]) * 6 + Int(p[i * 4 + 2])) / 10
        return UInt8(max(0, min(255, (235 - l) * 255 / 215)))
    }
    var seen = [Bool](repeating: false, count: w * h)
    for start in 0..<w * h where !seen[start] && ink[start] > 0 {
        var shape = [start], next = 0
        seen[start] = true
        while next < shape.count {
            let i = shape[next]; next += 1
            for j in [i - 1, i + 1, i - w, i + w] where j >= 0 && j < w * h && !seen[j] && ink[j] > 0 {
                seen[j] = true; shape.append(j)
            }
        }
        if shape.count < 1000 { for i in shape { ink[i] = 0 } }
    }
    var x0 = w, x1 = 0, y0 = h, y1 = 0
    for y in 0..<h {
        for x in 0..<w where ink[y * w + x] > 0 {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
    }
    for i in 0..<w * h { let a = ink[i]; p[i * 4] = a; p[i * 4 + 1] = a; p[i * 4 + 2] = a; p[i * 4 + 3] = a }
    return c.makeImage()!.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1))!
}

let mask = emblemMask(args[1])

// Draws everything on a 1024-point grid, scaled to the wanted pixel size.
func render(_ px: Int) -> CGImage {
    let c = context(px, px)
    c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    c.interpolationQuality = .high
    let unit = CGFloat(px) / 1024     // shadows ignore the scale above
    let small = px <= 64              // sliders turn to mush when tiny: show the symbol only
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * unit), blur: 28 * unit, color: rgb(0, 0.4))
    c.addPath(shape); c.setFillColor(rgb(0x140F33)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(gradient([rgb(0x35206E), rgb(0x0A0920)]),
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.drawRadialGradient(gradient([rgb(0x9A4DFF, 0.55), rgb(0x9A4DFF, 0)]),
                         startCenter: CGPoint(x: 512, y: 540), startRadius: 0,
                         endCenter: CGPoint(x: 512, y: 540), endRadius: 430, options: [])

    // The symbol.
    let height: CGFloat = small ? 690 : (variant == "B" ? 750 : 690)
    let width = height * CGFloat(mask.width) / CGFloat(mask.height)
    let box = CGRect(x: 512 - width / 2, y: 512 - height / 2, width: width, height: height)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 44 * unit, color: rgb(0xFFC766, 0.55))
    if variant == "B" && !small { c.setAlpha(0.88) }
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.clip(to: box, mask: mask)
    c.drawLinearGradient(gradient([rgb(0xFFF6D5), rgb(0xF3C567), rgb(0xD9973A)]),
                         start: CGPoint(x: 512, y: box.maxY), end: CGPoint(x: 512, y: box.minY), options: [])
    c.endTransparencyLayer()
    c.restoreGState()

    // Equalizer sliders. Knob heights (0...1) trace a typical "smile" curve.
    if !small {
        let flanking: [(CGFloat, CGFloat)] = [(180, 0.80), (251, 0.62), (322, 0.38), (702, 0.34), (773, 0.58), (844, 0.76)]
        let across: [(CGFloat, CGFloat)] = [(198, 0.76), (342, 0.40), (682, 0.30), (826, 0.68)]
        let bottom: CGFloat = variant == "B" ? 222 : 270, top: CGFloat = variant == "B" ? 660 : 754
        for (x, level) in (variant == "B" ? across : flanking) {
            let y = bottom + (top - bottom) * level
            let track = CGPath(roundedRect: CGRect(x: x - 8, y: bottom, width: 16, height: top - bottom),
                               cornerWidth: 8, cornerHeight: 8, transform: nil)
            c.addPath(track); c.setFillColor(rgb(0xFFFFFF, variant == "B" ? 0.10 : 0.14)); c.fillPath()
            c.saveGState()
            c.addPath(track); c.clip()
            c.clip(to: CGRect(x: x - 8, y: bottom, width: 16, height: y - bottom))
            c.drawLinearGradient(gradient([rgb(0x2FE6F5), rgb(0x7A7CFF), rgb(0xF45BD0)]),
                                 start: CGPoint(x: x, y: bottom), end: CGPoint(x: x, y: top), options: [])
            c.restoreGState()
            let knob = CGRect(x: x - 29, y: y - 17, width: 58, height: 34)
            let knobPath = CGPath(roundedRect: knob, cornerWidth: 17, cornerHeight: 17, transform: nil)
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -7 * unit), blur: 14 * unit, color: rgb(0, 0.5))
            c.addPath(knobPath); c.setFillColor(rgb(0xF4F2FF)); c.fillPath()
            c.restoreGState()
            c.saveGState()
            c.addPath(knobPath); c.clip()
            c.drawLinearGradient(gradient([rgb(0xFFFFFF), rgb(0xC9C4E6)]),
                                 start: CGPoint(x: x, y: knob.maxY), end: CGPoint(x: x, y: knob.minY), options: [])
            c.restoreGState()
        }
    }

    // Thin highlight around the edge.
    c.addPath(shape); c.setStrokeColor(rgb(0xFFFFFF, 0.16)); c.setLineWidth(5); c.strokePath()
    c.restoreGState()
    return c.makeImage()!
}

func save(_ image: CGImage, _ name: String) {
    let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: args[2]).appendingPathComponent(name))
}

try! FileManager.default.createDirectory(atPath: args[2], withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    save(render(size), "icon_\(size)x\(size).png")
    save(render(size * 2), "icon_\(size)x\(size)@2x.png")
}
