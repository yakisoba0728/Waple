import CoreGraphics
import CoreText
import Foundation
import simd
import WapleCore

/// Independent outline-based multi-channel distance field. Curves are flattened to subpixel
/// chords. Adjacent sharp edges have different two-channel masks so the median reconstructs
/// the nearest contour while the third channel carries the distance to an adjacent edge.
struct TextDistanceField {
    let width: Int
    let height: Int
    let range: Float
    let rgba: Data

    private struct Edge {
        let a, b: SIMD2<Float>
        let excluded: Int
    }

    /// CoreText has already shaped and positioned each run, including ligatures and the fallback
    /// font cascade. Bitmap emoji must keep their original color, so use the CoreText path for
    /// a line containing such glyphs.
    static func glyphs(lines: [CTLine], origins: [CGPoint], width: Int, height: Int,
                       range: Float) -> TextDistanceField? {
        guard lines.count == origins.count, width > 0, height > 0,
              width <= 4_194_304 / height, range.isFinite, range > 0, range <= 128 else { return nil }
        let outline = CGMutablePath()
        let extent = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: -CGFloat(range), dy: -CGFloat(range))
        var glyphCount = 0
        for (line, origin) in zip(lines, origins) {
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let object = attributes[kCTFontAttributeName], CFGetTypeID(object as CFTypeRef) == CTFontGetTypeID()
                else { return nil }
                let font = object as! CTFont
                guard !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) else { return nil }
                let count = CTRunGetGlyphCount(run)
                guard count <= 8192 - glyphCount else { return nil }
                glyphCount += count
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var points = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &points)
                for i in glyphs.indices {
                    let baseline = CGPoint(x: origin.x + points[i].x, y: origin.y - points[i].y)
                    guard let path = CTFontCreatePathForGlyph(font, glyphs[i], nil) else { continue }
                    let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: baseline.x, ty: baseline.y)
                    guard extent.intersects(path.boundingBoxOfPath.applying(transform)) else { continue }
                    outline.addPath(path, transform: transform)
                }
            }
        }
        guard !outline.isEmpty else { return nil }
        return generate(path: outline, width: width, height: height, range: range)
    }

    private static func edges(of path: CGPath) -> [Edge]? {
        var edges: [Edge] = []
        var contour: [SIMD2<Float>] = []
        var valid = true
        func append(_ p: SIMD2<Float>) {
            guard p.x.isFinite, p.y.isFinite, abs(p.x) < 1e7, abs(p.y) < 1e7,
                  edges.count + contour.count < 131_072 else { valid = false; return }
            let p = (p * Float(256)).rounded(.toNearestOrAwayFromZero) / Float(256)
            if let previous = contour.last, simd_distance_squared(previous, p) < 1e-10 { return }
            contour.append(p)
        }
        func close() {
            defer { contour.removeAll(keepingCapacity: true) }
            if contour.first == contour.last && !contour.isEmpty { contour.removeLast() }
            let n = contour.count
            guard n >= 3 else { return }
            var color = 0
            for i in contour.indices {
                let a = contour[i], b = contour[(i + 1) % n]
                let previous = contour[(i + n - 1) % n]
                let tangent = simd_normalize(b - a), incoming = simd_normalize(a - previous)
                if i > 0 && simd_dot(tangent, incoming) < 0.96 { color = (color + 1) % 3 }
                if i == n - 1 && color == 0 { color = 1 }
                edges.append(Edge(a: a, b: b, excluded: color))
            }
        }
        func flatten(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, depth: Int) {
            guard valid else { return }
            let first = simd_length_squared(a - 2 * b + c), last = simd_length_squared(b - 2 * c + d)
            if max(first, last) <= 0.015625 || depth >= 10 { append(d); return }
            let ab = (a + b) * 0.5, bc = (b + c) * 0.5, cd = (c + d) * 0.5
            let p = (ab + bc) * 0.5, q = (bc + cd) * 0.5, m = (p + q) * 0.5
            flatten(a, ab, p, m, depth: depth + 1)
            flatten(m, q, cd, d, depth: depth + 1)
        }
        path.applyWithBlock { pointer in
            guard valid else { return }
            let element = pointer.pointee
            func point(_ i: Int) -> SIMD2<Float> {
                let p = element.points[i]
                return SIMD2(Float(p.x), Float(p.y))
            }
            switch element.type {
            case .moveToPoint: close(); append(point(0))
            case .addLineToPoint: append(point(0))
            case .addQuadCurveToPoint:
                guard let a = contour.last else { valid = false; return }
                let b = point(0), d = point(1)
                flatten(a, (a + 2 * b) / 3, (d + 2 * b) / 3, d, depth: 0)
            case .addCurveToPoint:
                guard let a = contour.last else { valid = false; return }
                flatten(a, point(0), point(1), point(2), depth: 0)
            case .closeSubpath: close()
            @unknown default: valid = false
            }
        }
        close()
        return valid && !edges.isEmpty ? edges : nil
    }

    static func generate(path: CGPath, width: Int, height: Int, range: Float) -> TextDistanceField? {
        guard width > 0, height > 0, width <= 4_194_304 / height,
              range.isFinite, range > 0, range <= 128, let edges = edges(of: path) else { return nil }
        let radius = range * 0.5
        var nearest = [SIMD3<Float>](repeating: SIMD3(repeating: radius * radius), count: width * height)
        var work = 0
        for edge in edges {
            let low = simd_min(edge.a, edge.b) - radius
            let high = simd_max(edge.a, edge.b) + radius
            guard let left = safeInt(Double(low.x)), let top = safeInt(Double(low.y)),
                  let right = safeInt(Double(high.x)), let bottom = safeInt(Double(high.y)) else { return nil }
            let x0 = max(0, left), y0 = max(0, top)
            let x1 = min(width, right + 1), y1 = min(height, bottom + 1)
            guard x0 < x1, y0 < y1 else { continue }
            work += (x1 - x0) * (y1 - y0)
            guard work <= 33_554_432 else { return nil }
            let direction = edge.b - edge.a
            let inverse = 1 / simd_length_squared(direction)
            let c = (edge.excluded + 1) % 3, d = (edge.excluded + 2) % 3
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let offset = SIMD2(Float(x) + 0.5, Float(y) + 0.5) - edge.a
                    let t = min(1, max(0, simd_dot(direction, offset) * inverse))
                    let squared = simd_length_squared(offset - direction * t)
                    let index = y * width + x
                    nearest[index][c] = min(nearest[index][c], squared)
                    nearest[index][d] = min(nearest[index][d], squared)
                }
            }
        }
        // Evaluate winding at the same texel centers as the distances. CoreGraphics can
        // round clipped curves differently for the same glyph straddling two tile gutters.
        // Use half-open y intervals so a shared vertex contributes exactly once.
        var rows = [[Int]](repeating: [], count: height)
        var intersections = 0
        for (i, edge) in edges.enumerated() where edge.a.y != edge.b.y {
            guard let low = safeInt(ceil(Double(min(edge.a.y, edge.b.y)) - 0.5)),
                  let high = safeInt(ceil(Double(max(edge.a.y, edge.b.y)) - 0.5)) else { return nil }
            let start = max(0, low), end = min(height, high)
            guard start < end else { continue }
            intersections += end - start
            guard intersections <= 4_194_304 else { return nil }
            for y in start..<end { rows[y].append(i) }
        }
        var inside = [Bool](repeating: false, count: width * height)
        for y in rows.indices where !rows[y].isEmpty {
            var crossings = [(x: Double, step: Int)]()
            for index in rows[y] {
                let edge = edges[index]
                let a = SIMD2<Double>(edge.a), b = SIMD2<Double>(edge.b)
                let t = (Double(y) + 0.5 - a.y) / (b.y - a.y)
                crossings.append((a.x + t * (b.x - a.x), b.y > a.y ? 1 : -1))
            }
            crossings.sort { $0.x < $1.x }
            var next = 0, winding = 0
            for x in 0..<width {
                while next < crossings.count && crossings[next].x <= Double(x) + 0.5 {
                    winding += crossings[next].step
                    next += 1
                }
                inside[y * width + x] = winding != 0
            }
        }
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in nearest.indices {
                let factor: Float = inside[i] ? 1 / range : -1 / range
                for channel in 0..<3 { p[i * 4 + channel] = byte(0.5 + sqrt(nearest[i][channel]) * factor) }
                p[i * 4 + 3] = 255
            }
        }
        return TextDistanceField(width: width, height: height, range: range, rgba: bytes)
    }

    private static func byte(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8(clamping: Int((max(0, min(1, value)) * 255).rounded()))
    }

    /// Convert at atlas resolution before passing styled text to the ordinary color/effect
    /// pipeline. The direct perspective path keeps the field and uses screen-space derivatives.
    func raster(style: TextRasterizer.Style, tint: SIMD3<Float>) -> Data {
        let outline = style.activeOutlineWidth
        let blur = style.activeBlurSize
        let shadow = style.activeShadowSize
        let offset = style.activeShadowOffset
        let offsetX = safeInt(Double(floor(offset.x))) ?? 0
        let offsetY = safeInt(Double(floor(offset.y))) ?? 0
        let fx = offset.x - Float(offsetX), fy = offset.y - Float(offsetY)
        let opacity = style.dropShadowOpacity.isFinite ? min(max(style.dropShadowOpacity, 0), 1) : 0
        let background = style.backgroundColor * style.backgroundBrightness
        func coverage(_ d: Float, _ radius: Float) -> Float {
            if !style.blur && !style.dropShadow { return min(1, max(0, d + 0.5)) }
            let t = min(1, max(0, d / max(1, 2 * radius) + 0.5))
            return t * t * (3 - 2 * t)
        }
        var result = Data(count: rgba.count)
        rgba.withUnsafeBytes { bytes in
            let field = bytes.bindMemory(to: UInt8.self)
            func distance(_ x: Int, _ y: Int) -> Float {
                guard x >= 0, y >= 0, x < width, y < height else { return -0.5 * range }
                let i = (y * width + x) * 4
                let r = field[i], g = field[i+1], b = field[i+2]
                let median = max(min(r, g), min(max(r, g), b))
                return (Float(median) / 255 - 0.5) * range
            }
            result.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let d = distance(x, y)
                        let fill = coverage(d, blur)
                        var a = style.outline ? coverage(d + outline, blur) : fill
                        var color = style.outline ? style.outlineColor * (1 - fill) + tint * fill : tint
                        if style.dropShadow {
                            let sx = x - offsetX, sy = y - offsetY
                            let top = distance(sx, sy) * (1 - fx) + distance(sx - 1, sy) * fx
                            let bottom = distance(sx, sy - 1) * (1 - fx) + distance(sx - 1, sy - 1) * fx
                            let sd = top * (1 - fy) + bottom * fy
                            let behind = coverage(sd + outline, shadow) * opacity * (1 - a)
                            color = (color * a + style.dropShadowColor * behind) / max(1e-6, a + behind)
                            a += behind
                        }
                        if style.opaqueBackground {
                            color = color * a + background * (1 - a)
                            a = 1
                        }
                        if a <= 0 { continue }
                        let i = (y * width + x) * 4
                        p[i] = Self.byte(color.x); p[i + 1] = Self.byte(color.y)
                        p[i + 2] = Self.byte(color.z); p[i + 3] = Self.byte(a)
                    }
                }
            }
        }
        return result
    }
}
