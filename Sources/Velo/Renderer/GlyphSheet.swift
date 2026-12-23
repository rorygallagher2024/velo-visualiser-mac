import AppKit
import CoreText
import Metal

/// Letters a shader can draw at any size.
///
/// Each glyph is stored as distance to its outline rather than as a picture, so
/// one small sheet stays sharp from a caption to half the height of a 4K canvas.
/// It lives in a plain buffer, which a scene hands over as its `historyBuffer`.
final class GlyphSheet {

    static let cell = 96
    /// Font size inside a cell, leaving room for the falloff round the outline.
    static let em: CGFloat = 66
    /// Distance, in cell pixels, that a stored byte spans either side of 0.5.
    static let reach: Float = 12

    let buffer: MTLBuffer?
    private var slot: [Character: Int] = [:]
    private var advance: [Float] = []

    init(device: MTLDevice, fontName: String, characters: String) {
        Velo.registerFonts()
        let letters = Array(Set(characters)).sorted()
        let n = Self.cell
        buffer = device.makeBuffer(length: letters.count * n * n, options: .storageModeShared)
        let font = NSFont(name: fontName, size: Self.em)
            ?? NSFont.systemFont(ofSize: Self.em, weight: .medium)
        guard let out = buffer?.contents().bindMemory(to: UInt8.self, capacity: letters.count * n * n)
        else { return }

        var pixels = [UInt8](repeating: 0, count: n * n)
        for (i, letter) in letters.enumerated() {
            slot[letter] = i
            for k in pixels.indices { pixels[k] = 0 }
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: String(letter),
                attributes: [.font: font, .foregroundColor: NSColor.white]))
            advance.append(Float(CTLineGetTypographicBounds(line, nil, nil, nil) / Self.em))
            pixels.withUnsafeMutableBytes { raw in
                guard let context = CGContext(
                    data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8,
                    bytesPerRow: n, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                context.textPosition = CGPoint(x: 15, y: 24)
                CTLineDraw(line, context)
            }
            let inside = Self.distances(pixels, invert: true)
            let outside = Self.distances(pixels, invert: false)
            for k in 0..<(n * n) {
                let d = (inside[k] - outside[k]) / Self.reach
                out[i * n * n + k] = UInt8(min(max(d * 0.5 + 0.5, 0), 1) * 255)
            }
        }
    }

    /// Exact distance to the shape, by parabolas along rows and then columns.
    /// Edge pixels start from their coverage, which places the outline between
    /// pixels; without that, big letters come out with a wobble.
    private static func distances(_ pixels: [UInt8], invert: Bool) -> [Float] {
        let n = cell
        var grid = [Float](repeating: 0, count: n * n)
        for k in grid.indices {
            var a = Float(pixels[k]) / 255
            if invert { a = 1 - a }
            let d = max(0.5 - a, 0)
            grid[k] = a <= 0 ? 1e9 : d * d
        }
        var f = [Float](repeating: 0, count: n)
        var v = [Int](repeating: 0, count: n)
        var z = [Float](repeating: 0, count: n + 1)
        func pass(_ start: Int, _ stride: Int) {
            for i in 0..<n { f[i] = grid[start + i * stride] }
            var k = 0
            v[0] = 0; z[0] = -.infinity; z[1] = .infinity
            for q in 1..<n {
                var s: Float
                repeat {
                    let p = v[k]
                    s = ((f[q] + Float(q * q)) - (f[p] + Float(p * p))) / Float(2 * (q - p))
                    if s > z[k] { break }
                    k -= 1
                } while k >= 0
                k += 1
                v[k] = q; z[k] = s; z[k + 1] = .infinity
            }
            k = 0
            for q in 0..<n {
                while z[k + 1] < Float(q) { k += 1 }
                let r = Float(q - v[k])
                grid[start + q * stride] = f[v[k]] + r * r
            }
        }
        for x in 0..<n { pass(x, n) }
        for y in 0..<n { pass(y * n, 1) }
        return grid.map { sqrtf($0) }
    }

    /// Where each letter of a centred line goes: x, y, size, slot.
    func place(_ text: String, x: Float, y: Float, size: Float) -> [SIMD4<Float>] {
        let letters = text.compactMap { c in slot[c].map { ($0, advance[$0]) } }
        var at = x - letters.reduce(0) { $0 + $1.1 } * size / 2
        return letters.map { index, wide in
            defer { at += wide * size }
            // Capitals are about 0.7 of the size tall; centre on that.
            return SIMD4(at, y - size * 0.35, size, Float(index))
        }
    }

    /// `glyphAt(p, g, sheet, px)`: how much of a pixel at `p` a placed letter
    /// covers. `px` is the size of a pixel in the same units as `p`.
    static let shader = """
        constant int GLYPH_CELL = \(cell);

        static inline float glyphAt(float2 p, float4 g, device const uchar *sheet, float px)
        {
            float2 q = (p - g.xy) / g.z * \(Float(em)) + float2(15.0, 24.0);
            if (g.z <= 0.0 || any(q < 1.0) || any(q > float(GLYPH_CELL) - 2.0)) { return 0.0; }
            q.y = float(GLYPH_CELL) - q.y;
            q -= 0.5;
            int2 i = int2(floor(q));
            float2 f = q - float2(i);
            int base = int(g.w + 0.5) * GLYPH_CELL * GLYPH_CELL + i.y * GLYPH_CELL + i.x;
            float a = mix(float(sheet[base]), float(sheet[base + 1]), f.x);
            float b = mix(float(sheet[base + GLYPH_CELL]), float(sheet[base + GLYPH_CELL + 1]), f.x);
            float d = (mix(a, b, f.y) / 255.0 - 0.5) * 2.0 * \(reach) / \(Float(em)) * g.z;
            return smoothstep(-0.6 * px, 0.6 * px, d);
        }
        """
}
