import CoreGraphics
import CoreText
import Foundation
import simd

struct Triangle: Sendable {
    let a: SIMD3<Float>
    let b: SIMD3<Float>
    let c: SIMD3<Float>
}

enum DepthError: LocalizedError {
    case invalidSTL
    case emptyGeometry
    case unsupportedGlyph
    case invalidSettings
    case edgeOnGeometry

    var errorDescription: String? {
        switch self {
        case .invalidSTL: "无法读取 STL。请选择有效的二进制或 ASCII STL 文件。"
        case .emptyGeometry: "没有可渲染的模型。"
        case .unsupportedGlyph: "文字包含无法挤出为 3D 的字符，请使用有字形轮廓的文字。"
        case .invalidSettings: "立体配置超出有效范围。"
        case .edgeOnGeometry: "当前角度或尺寸下看不到模型。请调整角度或放大模型。"
        }
    }
}

enum DepthRenderer {
    struct RotationBounds: Sendable {
        let center: SIMD3<Double>
        let diameter: Double

        init(_ triangles: [Triangle]) throws {
            var lower = SIMD3<Double>(repeating: .infinity)
            var upper = SIMD3<Double>(repeating: -.infinity)
            for (index, triangle) in triangles.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                let a = SIMD3<Double>(triangle.a), b = SIMD3<Double>(triangle.b), c = SIMD3<Double>(triangle.c)
                lower = simd_min(lower, simd_min(a, simd_min(b, c)))
                upper = simd_max(upper, simd_max(a, simd_max(b, c)))
            }
            diameter = simd_length(upper - lower)
            guard diameter.isFinite, diameter > 0 else { throw DepthError.emptyGeometry }
            center = lower + (upper - lower) / 2
        }
    }

    static func loadSTL(_ data: Data) throws -> [Triangle] {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            if bytes.count >= 84 {
                let count = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 80, as: UInt32.self)))
                if bytes.count == 84 + count * 50 {
                    guard count > 0 else { throw DepthError.emptyGeometry }
                    return try binarySTL(bytes, count: count)
                }
            }

            var stl = ASCIIScanner(bytes: bytes)
            return try stl.triangles()
        }
    }

    static func mesh(for text: String, extrusion: Double) throws -> [Triangle] {
        guard extrusion.isFinite, extrusion > 0, extrusion <= Double(Float.greatestFiniteMagnitude) / 100 else {
            throw DepthError.invalidSettings
        }

        let fontSize: CGFloat = 100
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let front = Float(extrusion * Double(fontSize) / 2)
        var triangles: [Triangle] = []

        for (lineIndex, textLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            try Task.checkCancellation()
            let attributed = NSAttributedString(string: String(textLine), attributes: [fontKey: font])
            let line = CTLineCreateWithAttributedString(attributed)
            let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
            let baseline = -CGFloat(lineIndex) * fontSize * 1.25

            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let runFont = (CTRunGetAttributes(run) as NSDictionary).object(forKey: kCTFontAttributeName) as! CTFont
                let glyphCount = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
                var positions = [CGPoint](repeating: .zero, count: glyphCount)
                let range = CFRange(location: 0, length: 0)
                CTRunGetGlyphs(run, range, &glyphs)
                CTRunGetPositions(run, range, &positions)

                for index in glyphs.indices {
                    try Task.checkCancellation()
                    var glyph = glyphs[index]
                    guard glyph != 0 else { throw DepthError.unsupportedGlyph }
                    let position = positions[index]
                    var transform = CGAffineTransform(translationX: position.x - lineWidth / 2, y: position.y + baseline)
                    guard let path = CTFontCreatePathForGlyph(runFont, glyph, &transform) else {
                        let bounds = CTFontGetBoundingRectsForGlyphs(runFont, .default, &glyph, nil, 1)
                        guard bounds.isEmpty else { throw DepthError.unsupportedGlyph }
                        continue
                    }
                    extrude(path, front: front, into: &triangles)
                }
            }
        }

        guard !triangles.isEmpty else { throw DepthError.emptyGeometry }
        return triangles
    }

    static func render(_ triangles: [Triangle], width: Int, height: Int, yaw: Double, pitch: Double,
                       scale: Double = 0.78, rotationBounds: RotationBounds? = nil) throws -> [Float] {
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, yaw.isFinite, pitch.isFinite, scale.isFinite, scale > 0, scale <= 1 else {
            throw DepthError.invalidSettings
        }
        guard !triangles.isEmpty else { throw DepthError.emptyGeometry }

        let yaw = yaw.truncatingRemainder(dividingBy: 360) * .pi / 180
        let pitch = pitch.truncatingRemainder(dividingBy: 360) * .pi / 180
        let sinYaw = sin(yaw), cosYaw = cos(yaw)
        let sinPitch = sin(pitch), cosPitch = cos(pitch)

        func rotate(_ v: SIMD3<Double>) -> SIMD3<Double> {
            let x = v.x * cosYaw + v.z * sinYaw
            let z = -v.x * sinYaw + v.z * cosYaw
            return SIMD3(x, v.y * cosPitch - z * sinPitch, v.y * sinPitch + z * cosPitch)
        }

        let center: SIMD3<Double>
        let magnification: Double
        let zSpan: Double
        let flat: Bool
        if let rotationBounds {
            center = rotate(rotationBounds.center)
            magnification = scale * Double(min(width, height)) / rotationBounds.diameter
            zSpan = rotationBounds.diameter
            flat = false
        } else {
            var minimum = SIMD3<Double>(repeating: .infinity)
            var maximum = SIMD3<Double>(repeating: -.infinity)
            for (index, triangle) in triangles.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                let a = rotate(SIMD3<Double>(triangle.a)), b = rotate(SIMD3<Double>(triangle.b))
                let c = rotate(SIMD3<Double>(triangle.c))
                minimum = simd_min(minimum, simd_min(a, simd_min(b, c)))
                maximum = simd_max(maximum, simd_max(a, simd_max(b, c)))
            }
            let span = maximum - minimum
            guard span.x > 0, span.y > 0 else { throw DepthError.edgeOnGeometry }
            center = minimum + span / 2
            magnification = scale * min(Double(width) / span.x, Double(height) / span.y)
            zSpan = span.z
            flat = span.z <= max(span.x, span.y) * 1e-12
        }

        func project(_ vertex: SIMD3<Float>) -> SIMD3<Double> {
            let point = rotate(SIMD3<Double>(vertex)) - center
            let z = flat ? 1 : 0.62 + point.z / zSpan * 0.76
            return SIMD3(point.x * magnification + Double(width) / 2,
                         Double(height) / 2 - point.y * magnification,
                         z)
        }

        var depth = [Float](repeating: 0, count: pixelCount)
        for (index, triangle) in triangles.enumerated() {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            rasterize(project(triangle.a), project(triangle.b), project(triangle.c), width: width, height: height, depth: &depth)
        }
        if rotationBounds == nil, !depth.contains(where: { $0 > 0 }) { throw DepthError.edgeOnGeometry }
        return depth
    }

    private static func binarySTL(_ bytes: UnsafeRawBufferPointer, count: Int) throws -> [Triangle] {
        func scalar(at offset: Int) -> Float {
            Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        func vertex(at offset: Int) throws -> SIMD3<Float> {
            try stlVertex(x: scalar(at: offset), y: scalar(at: offset + 4), z: scalar(at: offset + 8))
        }

        var triangles: [Triangle] = []
        triangles.reserveCapacity(count)
        for index in 0..<count {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            let offset = 84 + index * 50 + 12
            triangles.append(try Triangle(a: vertex(at: offset), b: vertex(at: offset + 12), c: vertex(at: offset + 24)))
        }
        return triangles
    }

    private static func stlVertex(x: Float, y: Float, z: Float) throws -> SIMD3<Float> {
        guard x.isFinite, y.isFinite, z.isFinite else { throw DepthError.invalidSTL }
        // STL models are Z-up. The camera looks along the negative Z axis with Y up.
        return SIMD3(x, z, -y)
    }

    private struct ASCIIScanner {
        let bytes: UnsafeRawBufferPointer
        var position = 0

        mutating func triangles() throws -> [Triangle] {
            if bytes.prefix(3).elementsEqual([0xEF, 0xBB, 0xBF]) { position = 3 }
            try expect("solid")
            var triangles: [Triangle] = []

            repeat {
                skipLine()
                while true {
                    let keyword = token()
                    if keyword == "endsolid" { break }
                    guard keyword == "facet" else { throw DepthError.invalidSTL }
                    if triangles.count.isMultiple(of: 4096) { try Task.checkCancellation() }
                    try expect("normal")
                    for _ in 0..<3 { _ = try scalar() }
                    try expect("outer")
                    try expect("loop")
                    let a = try vertex(), b = try vertex(), c = try vertex()
                    try expect("endloop")
                    try expect("endfacet")
                    triangles.append(Triangle(a: a, b: b, c: c))
                }
                skipLine()
                guard let next = token() else { break }
                guard next == "solid" else { throw DepthError.invalidSTL }
            } while true

            guard !triangles.isEmpty else { throw DepthError.emptyGeometry }
            return triangles
        }

        private mutating func vertex() throws -> SIMD3<Float> {
            try expect("vertex")
            return try stlVertex(x: scalar(), y: scalar(), z: scalar())
        }

        private mutating func expect(_ keyword: String) throws {
            guard token() == keyword else { throw DepthError.invalidSTL }
        }

        private mutating func scalar() throws -> Float {
            guard let word = token(), let value = Float(word) else { throw DepthError.invalidSTL }
            return value
        }

        private mutating func token() -> String? {
            while position < bytes.count, Self.isSpace(bytes[position]) { position += 1 }
            let start = position
            while position < bytes.count, !Self.isSpace(bytes[position]) { position += 1 }
            guard start < position else { return nil }
            return String(decoding: bytes[start..<position], as: UTF8.self)
        }

        private mutating func skipLine() {
            while position < bytes.count, bytes[position] != 10, bytes[position] != 13 { position += 1 }
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            byte == 32 || (9...13).contains(byte)
        }
    }

    private struct OutlineEdge {
        let low: SIMD2<Float>
        let high: SIMD2<Float>
        let slope: Float

        init(_ start: SIMD2<Float>, _ end: SIMD2<Float>) {
            low = start.y < end.y ? start : end
            high = start.y < end.y ? end : start
            slope = (high.x - low.x) / (high.y - low.y)
        }

        func x(at y: Float) -> Float {
            low.x + (y - low.y) * slope
        }
    }

    private static func extrude(_ path: CGPath, front: Float, into triangles: inout [Triangle]) {
        var edges: [OutlineEdge] = []
        var start = SIMD2<Float>.zero
        var previous = SIMD2<Float>.zero

        func addWall(to point: SIMD2<Float>) {
            guard point != previous else { return }
            if previous.y != point.y { edges.append(OutlineEdge(previous, point)) }
            let a = SIMD3(previous.x, previous.y, front)
            let b = SIMD3(point.x, point.y, front)
            let c = SIMD3(previous.x, previous.y, -front)
            let d = SIMD3(point.x, point.y, -front)
            triangles.append(Triangle(a: a, b: c, c: b))
            triangles.append(Triangle(a: b, b: c, c: d))
            previous = point
        }

        path.normalized().flattened(threshold: 0.1).applyWithBlock { entry in
            let element = entry.pointee
            switch element.type {
            case .moveToPoint:
                start = SIMD2(Float(element.points[0].x), Float(element.points[0].y))
                previous = start
            case .addLineToPoint:
                addWall(to: SIMD2(Float(element.points[0].x), Float(element.points[0].y)))
            case .closeSubpath:
                addWall(to: start)
            default:
                break
            }
        }

        // Within each Y band the contour edges are straight and their order is fixed.
        // Pairing successive crossings preserves the holes in letters like A and O.
        let heights = Set(edges.flatMap { [$0.low.y, $0.high.y] }).sorted()
        let byStart = edges.sorted { $0.low.y < $1.low.y }
        var active: [OutlineEdge] = []
        var next = 0
        for (low, high) in zip(heights, heights.dropFirst()) {
            active.removeAll { $0.high.y <= low }
            while next < byStart.count, byStart[next].low.y <= low {
                active.append(byStart[next])
                next += 1
            }
            let middle = low + (high - low) / 2
            active.sort { $0.x(at: middle) < $1.x(at: middle) }

            for index in stride(from: 1, to: active.count, by: 2) {
                let left = active[index - 1], right = active[index]
                let a = SIMD2(left.x(at: low), low), b = SIMD2(right.x(at: low), low)
                let c = SIMD2(left.x(at: high), high), d = SIMD2(right.x(at: high), high)
                for z in [front, -front] {
                    let a3 = SIMD3(a.x, a.y, z), b3 = SIMD3(b.x, b.y, z)
                    let c3 = SIMD3(c.x, c.y, z), d3 = SIMD3(d.x, d.y, z)
                    triangles.append(Triangle(a: a3, b: b3, c: c3))
                    triangles.append(Triangle(a: b3, b: d3, c: c3))
                }
            }
        }
    }

    private static func rasterize(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, width: Int, height: Int, depth: inout [Float]) {
        var top = a, middle = b, bottom = c
        if top.y > middle.y { swap(&top, &middle) }
        if middle.y > bottom.y { swap(&middle, &bottom) }
        if top.y > middle.y { swap(&top, &middle) }

        let firstRow = max(0, Int(ceil(top.y - 0.5)))
        let endRow = min(height, Int(ceil(bottom.y - 0.5)))
        guard firstRow < endRow else { return }
        let longSlope = (bottom - top) / (bottom.y - top.y)

        for row in firstRow..<endRow {
            let y = Double(row) + 0.5
            let long = top + longSlope * (y - top.y)
            let short: SIMD3<Double>
            if y < middle.y {
                short = top + (middle - top) * ((y - top.y) / (middle.y - top.y))
            } else {
                short = middle + (bottom - middle) * ((y - middle.y) / (bottom.y - middle.y))
            }

            let left = long.x < short.x ? long : short
            let right = long.x < short.x ? short : long
            let firstColumn = max(0, Int(ceil(left.x - 0.5 - 1e-9)))
            let endColumn = min(width, Int(floor(right.x + 0.5 + 1e-9)))
            guard firstColumn < endColumn, right.x > left.x else { continue }
            let slope = (right.z - left.z) / (right.x - left.x)
            var z = left.z + (Double(firstColumn) + 0.5 - left.x) * slope
            let rowStart = row * width
            for column in firstColumn..<endColumn {
                let pixel = rowStart + column
                depth[pixel] = max(depth[pixel], Float(min(max(z, 0.24), 1)))
                z += slope
            }
        }
    }
}
