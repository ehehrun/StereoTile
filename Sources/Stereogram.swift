import CoreGraphics
import Foundation

enum StereoDirection: String, CaseIterable, Identifiable, Sendable {
    case parallel = "平行视"
    case crossed = "交叉视"

    var id: Self { self }
}

enum Stereogram {
    enum RenderError: LocalizedError {
        case invalidDimensions
        case invalidSeparation
        case invalidDepth
        case bitmapAllocationFailed

        var errorDescription: String? {
            switch self {
            case .invalidDimensions: "输出尺寸与深度图不符。"
            case .invalidSeparation: "重复间距或立体强度超出可用范围。"
            case .invalidDepth: "深度值必须介于 0 到 1。"
            case .bitmapAllocationFailed: "无法创建位图。"
            }
        }
    }

    static func defaultTexture(size: Int = 16) throws -> CGImage {
        let context = try bitmap(width: size, height: size)
        let pixels = try pixelBuffer(of: context)
        let palette: [UInt32] = [
            0xff1f1941, 0xff234d8c, 0xff22a6a1, 0xff4fd08a,
            0xfff7d467, 0xfff48052, 0xffe44c78, 0xff9e6bd4,
            0xfff5a3cf, 0xffecefd0, 0xff6fbcf0, 0xffd73d94,
            0xff2d2b69, 0xffdcdf93, 0xfff9b740, 0xff2c7461
        ]
        var seed: UInt32 = 0x5d9d825d
        for index in 0..<(size * size) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            pixels[index] = palette[Int(seed >> 28)]
        }
        return try image(from: context)
    }

    static func render(
        depth: [Float],
        width: Int,
        height: Int,
        texture: CGImage,
        repeatWidth: Int,
        relief: Double,
        direction: StereoDirection = .parallel,
        lockBackground: Bool = false
    ) throws -> CGImage {
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, depth.count == pixelCount else {
            throw RenderError.invalidDimensions
        }
        guard repeatWidth >= 8, repeatWidth <= width / 2, (0...0.5).contains(relief) else {
            throw RenderError.invalidSeparation
        }

        let textureHeight = max(1, (CGFloat(repeatWidth) * CGFloat(texture.height) / CGFloat(texture.width)).rounded())
        let tileHeight = Int(min(CGFloat(height), textureHeight))
        let tile = try bitmap(width: repeatWidth, height: tileHeight)
        tile.setFillColor(gray: 1, alpha: 1)
        tile.fill(CGRect(x: 0, y: 0, width: repeatWidth, height: tileHeight))
        tile.interpolationQuality = .none
        tile.draw(texture, in: CGRect(
            x: 0,
            y: CGFloat(tileHeight) - textureHeight,
            width: CGFloat(repeatWidth),
            height: textureHeight
        ))
        let tilePixels = try pixelBuffer(of: tile)
        defer { withExtendedLifetime(tile) {} }

        let output = try bitmap(width: width, height: height)
        let pixels = try pixelBuffer(of: output)
        let farSeparation = Float(repeatWidth)
        let depthScale = Float(relief / (1 + relief))
        let directionSign: Float = direction == .parallel ? -1 : 1
        var leftProjection = [Int](repeating: 0, count: width)
        var rightProjection = [Int](repeating: 0, count: width)
        var visibleFromRight = [Bool](repeating: false, count: width)
        var matchingPixel = [Int](repeating: 0, count: width)
        var disparityToRight = lockBackground ? [Bool](repeating: false, count: width) : []

        for y in 0..<height {
            try Task.checkCancellation()
            let rowStart = y * width
            var nearestRightProjection = Int.max
            var nextDisparity = width
            for x in (0..<width).reversed() {
                let sample = depth[rowStart + x]
                guard sample >= 0, sample <= 1 else { throw RenderError.invalidDepth }
                let scaledDepth = sample * depthScale
                let separation = Int((farSeparation * (1 + directionSign * scaledDepth / (1 - scaledDepth))).rounded())
                let left = x - separation / 2
                let right = left + separation
                leftProjection[x] = left
                rightProjection[x] = right
                visibleFromRight[x] = right < nearestRightProjection
                nearestRightProjection = min(nearestRightProjection, right)
                matchingPixel[x] = x
                if lockBackground {
                    if separation != repeatWidth { nextDisparity = x }
                    disparityToRight[x] = nextDisparity != width && nextDisparity - x <= repeatWidth
                }
            }

            // A nearer surface can overtake either projection of a point behind it.
            // Only pairs visible from both eyes may constrain the same pixel color.
            var nearestLeftProjection = Int.min
            for x in 0..<width {
                let left = leftProjection[x]
                let right = rightProjection[x]
                if left > nearestLeftProjection, visibleFromRight[x], left >= 0, right < width {
                    matchingPixel[right] = left
                }
                nearestLeftProjection = max(nearestLeftProjection, left)
            }

            let tileStart = (y % tileHeight) * repeatWidth
            var previousDisparity = -repeatWidth - 1
            for x in 0..<width {
                var match = matchingPixel[x]
                if lockBackground {
                    if rightProjection[x] - leftProjection[x] != repeatWidth { previousDisparity = x }
                    // End copy chains one pitch beyond the nearest depth change, where every
                    // foreground stereo pair has already ended. Flat pixels there keep the tile phase.
                    if !disparityToRight[x] && x - previousDisparity > repeatWidth {
                        match = x
                    }
                }
                pixels[rowStart + x] = match == x
                    ? tilePixels[tileStart + x % repeatWidth]
                    : pixels[rowStart + match]
            }
        }

        return try image(from: output)
    }

    static func separation(for depth: Float, period: Float, relief: Double, direction: StereoDirection) -> Float {
        let scaled = Float(relief / (1 + relief)) * depth
        let offset = scaled / (1 - scaled)
        return period * (direction == .parallel ? 1 - offset : 1 + offset)
    }

    static func bitmap(width: Int, height: Int) throws -> CGContext {
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (_, sizeOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !rowOverflow, !sizeOverflow,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            throw RenderError.bitmapAllocationFailed
        }
        return context
    }

    static func pixelBuffer(of context: CGContext) throws -> UnsafeMutablePointer<UInt32> {
        guard let data = context.data else { throw RenderError.bitmapAllocationFailed }
        return data.assumingMemoryBound(to: UInt32.self)
    }

    static func image(from context: CGContext) throws -> CGImage {
        guard let image = context.makeImage() else { throw RenderError.bitmapAllocationFailed }
        return image
    }
}
