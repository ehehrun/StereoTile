import CoreGraphics
import Foundation

enum StereogramInspector {
    struct Result: Sendable {
        let depth: CGImage
        let uncertainty: CGImage
    }

    enum InspectionError: LocalizedError {
        case imageTooSmall
        case bitmapCreation
        case periodOutsideRange
        case periodNotFound

        var errorDescription: String? {
            switch self {
            case .imageTooSmall: "图片太小，无法比较横向重复纹理。"
            case .bitmapCreation: "无法创建检阅用的图像。"
            case .periodOutsideRange: "重复周期超出图片可分析的范围。"
            case .periodNotFound: "没有找到明确的横向重复周期。可手动设置周期再检阅。"
            }
        }
    }

    static func periodRange(for image: CGImage) -> ClosedRange<Int> {
        let (width, _) = WorkingImage.dimensions(for: image)
        // A source period must round to at least four pixels in the working image.
        let minimum = max(6, Int((3.5 * Double(image.width) / Double(width)).rounded(.up)))
        return minimum...max(minimum, image.width / 2)
    }

    static func estimatePeriod(in image: CGImage) throws -> Int {
        let bitmap = try WorkingImage(image)
        let width = bitmap.width
        let height = bitmap.height
        let range = 6...(width / 2)
        let sampleRows = min(32, height)
        let searchEnd = range.upperBound + max(3, range.upperBound / 12)
        var errors = [Double](repeating: 0, count: searchEnd + 1)

        for lag in 1...searchEnd {
            try Task.checkCancellation()
            var difference = 0
            var count = 0
            for row in 0..<sampleRows {
                let y = (row * height + height / 2) / sampleRows
                let rowStart = y * width
                for x in stride(from: row % 3, to: width - lag, by: 3) {
                    let center = x + lag / 2
                    // The sides usually expose more of the background repetition.
                    let weight = (center < width / 4 || center >= width * 3 / 4) ? 2 : 1
                    difference += weight * Int(colorDistance(bitmap.pixels[rowStart + x],
                                                            bitmap.pixels[rowStart + x + lag]))
                    count += weight
                }
            }
            errors[lag] = Double(difference) / Double(count)
        }

        let sorted = errors[range].sorted()
        let typical = sorted[sorted.count / 2]
        guard typical > 9 else { throw InspectionError.periodNotFound }

        var minima = [(lag: Int, quality: Double)]()
        for lag in range where errors[lag] <= errors[lag - 1] && errors[lag] < errors[lag + 1] {
            let radius = max(2, lag / 12)
            let leftShoulder = errors[(lag - radius)..<lag].max()!
            let rightShoulder = errors[(lag + 1)...(lag + radius)].max()!
            let prominence = min(leftShoulder, rightShoulder) - errors[lag]
            guard prominence > typical * 0.035, errors[lag] < typical * 0.88 else { continue }
            minima.append((lag, typical - errors[lag] + min(prominence, typical / 2) * 0.35))
        }
        guard let strongest = minima.max(by: { $0.quality < $1.quality }) else {
            throw InspectionError.periodNotFound
        }

        let selected = minima.first { candidate in
            if candidate.quality >= strongest.quality * 0.87 { return true }
            // A resize can align a multiple of the period better to the pixel grid.
            let multiple = Int((Double(strongest.lag) / Double(candidate.lag)).rounded())
            return multiple >= 2 && candidate.quality >= strongest.quality * 0.6
                && abs(strongest.lag - multiple * candidate.lag) <= multiple - 1
        }!

        let lag = selected.lag
        let curvature = errors[lag - 1] + errors[lag + 1] - 2 * errors[lag]
        let offset = (errors[lag - 1] - errors[lag + 1]) / (2 * curvature)
        let estimate = Int(((Double(lag) + offset) * Double(image.width) / Double(width)).rounded())
        let sourceRange = periodRange(for: image)
        return max(sourceRange.lowerBound, min(sourceRange.upperBound, estimate))
    }

    static func inspect(_ image: CGImage, repeatWidth: Int) throws -> CGImage {
        try analyze(image, repeatWidth: repeatWidth, direction: .parallel).depth
    }

    static func analyze(_ image: CGImage, repeatWidth: Int, direction: StereoDirection) throws -> Result {
        guard periodRange(for: image).contains(repeatWidth) else {
            throw InspectionError.periodOutsideRange
        }
        let bitmap = try WorkingImage(image)
        let period = Int((Double(repeatWidth) * Double(bitmap.width) / Double(image.width)).rounded())
        guard period >= 4 else { throw InspectionError.periodOutsideRange }
        let width = bitmap.width
        let height = bitmap.height
        let sampleCount = width * height
        let spread = max(1, period / 14)
        let minimum = direction == .parallel ? max(3, (period + 1) / 2) : max(2, period - spread)
        let maximum = direction == .parallel ? period + spread : period + period / 2
        let radius = max(2, min(8, period / 13))
        let rowRadius = max(1, min(3, period / 40))
        let windowRows = rowRadius * 2 + 1
        let windowWidth = radius * 2 + 1
        var bestScores = [Int32](repeating: .max, count: sampleCount)
        var nextScores = [Int32](repeating: .max, count: sampleCount)
        var disparities = [Int16](repeating: 0, count: sampleCount)
        var prefix = [Int32](repeating: 0, count: width + 1)
        var rowRing = [Int32](repeating: 0, count: width * windowRows)
        var columnSums = [Int32](repeating: 0, count: width)

        for lag in (minimum...maximum).reversed() {
            try Task.checkCancellation()
            let leftProjection = lag / 2
            let pairCount = width - lag
            let bias = Int32(abs(period - lag) * windowRows * windowWidth / 2)
            for x in 0..<width { columnSums[x] = 0 }

            // Match about the midpoint shared by the two eye projections.
            // Running sums give each candidate a small 2D window at O(1) per pixel.
            for paddedRow in 0..<(height + rowRadius * 2) {
                if paddedRow.isMultiple(of: 32) { try Task.checkCancellation() }
                let y = max(0, min(height - 1, paddedRow - rowRadius))
                let rowStart = y * width
                let ringStart = (paddedRow % windowRows) * width
                for x in 0..<pairCount {
                    prefix[x + 1] = prefix[x] + colorDistance(bitmap.pixels[rowStart + x],
                                                             bitmap.pixels[rowStart + x + lag])
                }
                let outputRow = paddedRow - 2 * rowRadius
                for x in 0..<pairCount {
                    let start = max(0, x - radius)
                    let end = min(pairCount, x + radius + 1)
                    let sum = prefix[end] - prefix[start]
                    let normalized = sum * Int32(windowWidth) / Int32(end - start)
                    let previous = paddedRow >= windowRows ? rowRing[ringStart + x] : 0
                    rowRing[ringStart + x] = normalized
                    columnSums[x] += normalized - previous

                    if outputRow >= 0 {
                        let index = outputRow * width + x + leftProjection
                        let score = columnSums[x] + bias
                        if score < bestScores[index] {
                            nextScores[index] = bestScores[index]
                            bestScores[index] = score
                            disparities[index] = Int16(lag)
                        } else if score < nextScores[index] {
                            nextScores[index] = score
                        }
                    }
                }
            }
        }

        let area = Int32(windowWidth * windowRows)
        var relief = [UInt16](repeating: 0, count: sampleCount)
        var histogram = [Int](repeating: 0, count: max(period - minimum, maximum - period) + 1)
        for index in 0..<sampleCount where disparities[index] > 0 {
            let difference = period - Int(disparities[index])
            let delta = max(0, direction == .parallel ? difference : -difference)
            guard delta > 0, bestScores[index] < area * 140 else { continue }
            relief[index] = UInt16(delta)
        }

        // Remove isolated disparity picks before scaling the visible depth range.
        var coherent = relief
        if height > 2 && width > 2 {
            for y in 1..<(height - 1) {
                try Task.checkCancellation()
                for x in 1..<(width - 1) {
                    let i = y * width + x
                    let horizontal = median(relief[i - 1], relief[i], relief[i + 1])
                    let vertical = median(relief[i - width], relief[i], relief[i + width])
                    coherent[i] = median(horizontal, relief[i], vertical)
                }
            }
        }
        for delta in coherent { histogram[Int(delta)] += 1 }
        let target = Int(Double(sampleCount - histogram[0]) * 0.95)
        var visible = 0
        var peak = 1
        for delta in 1..<histogram.count {
            visible += histogram[delta]
            if visible >= target {
                peak = delta
                break
            }
        }

        let pixels = Data(coherent.map { UInt8(min(255, Int($0) * 255 / peak)) })
        var uncertainty = [UInt8](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            let score = bestScores[index]
            let margin = nextScores[index] == .max ? 0 : (nextScores[index] - score) / area
            let poorMatch = score == .max ? 1.0 : min(1, Double(score / area) / 140)
            let ambiguous = 1 - min(1, Double(margin) / 32)
            let risk = max(poorMatch, ambiguous * 0.7)
            uncertainty[index] = UInt8((max(0, risk - 0.25) * 149).rounded())
        }
        return try Result(depth: depthImage(pixels, width: width, height: height),
                          uncertainty: warningOverlay(uncertainty, width: width, height: height))
    }

    private static func colorDistance(_ a: UInt32, _ b: UInt32) -> Int32 {
        abs(Int32(a & 255) - Int32(b & 255))
            + abs(Int32((a >> 8) & 255) - Int32((b >> 8) & 255))
            + abs(Int32((a >> 16) & 255) - Int32((b >> 16) & 255))
    }

    private static func median(_ a: UInt16, _ b: UInt16, _ c: UInt16) -> UInt16 {
        max(min(a, b), min(max(a, b), c))
    }

    private struct WorkingImage {
        let width: Int
        let height: Int
        let pixels: [UInt32]

        static func dimensions(for source: CGImage) -> (width: Int, height: Int) {
            let scale = min(1, 960 / Double(max(source.width, source.height)))
            return (max(1, Int((Double(source.width) * scale).rounded())),
                    max(1, Int((Double(source.height) * scale).rounded())))
        }

        init(_ source: CGImage) throws {
            let (width, height) = Self.dimensions(for: source)
            guard width >= 16, height >= 3 else { throw InspectionError.imageTooSmall }
            var pixels = [UInt32](repeating: 0, count: width * height)
            try pixels.withUnsafeMutableBytes { buffer in
                guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                                CGBitmapInfo.byteOrder32Little.rawValue) else {
                    throw InspectionError.bitmapCreation
                }
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(bounds)
                context.interpolationQuality = .medium
                context.draw(source, in: bounds)
            }
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }
}
