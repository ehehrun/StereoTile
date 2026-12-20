import CoreGraphics
import Foundation

struct MotifStereogram: Sendable {
    private struct Motif: Sendable {
        let image: CGImage
        let centerX: Double
        let centerY: Double
    }

    private struct Band: Sendable {
        let rows: Range<Int>
        let motifs: [Motif]

        var centerY: Double { Double(rows.lowerBound) + Double(rows.count) / 2 }
    }

    private struct Stamp {
        let width: Int
        let height: Int
        let pixels: [UInt32]
    }

    private let width: Int
    private let height: Int
    private let background: UInt32
    private let bands: [Band]

    init?(texture: CGImage) throws {
        let width = texture.width
        let height = texture.height
        let bitmap = try Stereogram.bitmap(width: width, height: height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(bounds)
        bitmap.draw(texture, in: bounds)
        let buffer = try Stereogram.pixelBuffer(of: bitmap)
        defer { withExtendedLifetime(bitmap) {} }

        let background = buffer[0]
        let blue = Int(background & 255)
        let green = Int((background >> 8) & 255)
        let red = Int((background >> 16) & 255)
        func isForeground(_ pixel: UInt32) -> Bool {
            abs(Int(pixel & 255) - blue) > 16
                || abs(Int((pixel >> 8) & 255) - green) > 16
                || abs(Int((pixel >> 16) & 255) - red) > 16
        }

        var occupiedRows = [Bool](repeating: false, count: height)
        for y in 0..<height {
            try Task.checkCancellation()
            let row = y * width
            if isForeground(buffer[row]) || isForeground(buffer[row + width - 1]) { return nil }
            occupiedRows[y] = (0..<width).contains { isForeground(buffer[row + $0]) }
        }
        guard occupiedRows.first == false, occupiedRows.last == false else { return nil }
        let rowBands = Self.occupiedRanges(occupiedRows, minimumGap: max(2, height / 64))
        guard !rowBands.isEmpty else { return nil }
        let image = try Stereogram.image(from: bitmap)

        var bands: [Band] = []
        for rows in rowBands {
            var top = [Int](repeating: rows.upperBound, count: width)
            var bottom = [Int](repeating: rows.lowerBound, count: width)
            for y in rows {
                try Task.checkCancellation()
                for x in 0..<width where isForeground(buffer[y * width + x]) {
                    top[x] = min(top[x], y)
                    bottom[x] = y + 1
                }
            }
            let columns = Self.occupiedRanges(zip(top, bottom).map { $0 < $1 }, minimumGap: max(2, width / 64))
            let motifs = try columns.map { columns in
                let y = top[columns].min()!
                let endY = bottom[columns].max()!
                let rect = CGRect(x: columns.lowerBound, y: y, width: columns.count, height: endY - y)
                guard let cropped = image.cropping(to: rect) else {
                    throw Stereogram.RenderError.bitmapAllocationFailed
                }
                return Motif(image: cropped, centerX: rect.midX, centerY: rect.midY)
            }
            bands.append(Band(rows: rows, motifs: motifs))
        }
        self.width = width
        self.height = height
        self.background = background
        self.bands = bands
    }

    func render(depth: [Float], width: Int, height: Int, repeatWidth: Int, relief: Double,
                direction: StereoDirection = .parallel, lockBackground: Bool = false) throws -> CGImage {
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, depth.count == pixelCount else {
            throw Stereogram.RenderError.invalidDimensions
        }
        guard repeatWidth >= 8, repeatWidth <= width / 2, (0...0.5).contains(relief) else {
            throw Stereogram.RenderError.invalidSeparation
        }
        for y in 0..<height {
            try Task.checkCancellation()
            let rowStart = y * width
            guard depth[rowStart..<(rowStart + width)].allSatisfy({ (0...1).contains($0) }) else {
                throw Stereogram.RenderError.invalidDepth
            }
        }

        let pitch = Double(repeatWidth)
        let nominalScale = pitch / Double(self.width)
        let tileHeight = max(1, Int((Double(self.height) * nominalScale).rounded()))
        var minimumPitch = min(pitch, Double(Stereogram.separation(
            for: 1, period: Float(repeatWidth), relief: relief, direction: direction
        )))
        if lockBackground && relief > 0 {
            // At most half a cycle is eased into the trailing transition.
            minimumPitch = min(minimumPitch, pitch / (1 + 3.0 / 8))
        }
        var motifScale = nominalScale
        for band in bands {
            for index in band.motifs.indices {
                let motif = band.motifs[index]
                let next = band.motifs[(index + 1) % band.motifs.count]
                let distance = next.centerX - motif.centerX
                    + (index + 1 == band.motifs.count ? Double(self.width) : 0)
                let spacing = distance * minimumPitch / Double(self.width)
                let halfWidths = Double(motif.image.width + next.image.width) / 2
                // Leave a pixel of background after rounding both stamp origins.
                guard spacing >= 3 else { throw Stereogram.RenderError.invalidSeparation }
                motifScale = min(motifScale, (spacing - 2) / halfWidths)
            }
        }
        for index in bands.indices {
            let band = bands[index]
            let next = bands[(index + 1) % bands.count]
            let wrap = index + 1 == bands.count ? Double(tileHeight) : 0
            let spacing = (next.centerY - band.centerY) * nominalScale + wrap
            let halfHeights = Double(band.rows.count + next.rows.count) / 2
            guard spacing >= 3 else { throw Stereogram.RenderError.invalidSeparation }
            motifScale = min(motifScale, (spacing - 2) / halfHeights)
        }

        let stamps = try bands.map { band in
            try band.motifs.map { try Self.stamp($0.image, scale: motifScale) }
        }
        let output = try Stereogram.bitmap(width: width, height: height)
        let pixels = try Stereogram.pixelBuffer(of: output)
        pixels.update(repeating: background, count: pixelCount)

        var phase = [Double](repeating: 0, count: width + 1)
        var occupied = [Bool](repeating: false, count: lockBackground ? width : 0)
        for tileTop in stride(from: 0, to: height, by: tileHeight) {
            for (band, bandStamps) in zip(bands, stamps) {
                try Task.checkCancellation()
                let top = tileTop + Int((Double(band.rows.lowerBound) * nominalScale).rounded())
                guard top < height else { continue }
                let bandEnd = tileTop + Int((Double(band.rows.upperBound) * nominalScale).rounded())
                let bottom = min(height, max(top + 1, bandEnd))
                let count = min(bottom - top, 5)
                // Take samples across the band to keep one displacement for the entire motif.
                let offsets = (0..<count).map { sample in
                    (top + (2 * sample + 1) * (bottom - top) / (2 * count)) * width
                }

                phase[0] = 0
                for x in 0..<width {
                    var sample: Float = 0
                    for offset in offsets { sample += depth[offset + x] }
                    let separation = Stereogram.separation(for: sample / Float(count), period: Float(repeatWidth),
                                                           relief: relief, direction: direction)
                    phase[x + 1] = phase[x] + 1 / Double(separation)
                    if lockBackground { occupied[x] = separation != Float(repeatWidth) }
                }
                let phaseOrigin: Double
                if lockBackground {
                    Self.anchor(&phase, to: repeatWidth, occupied: occupied)
                    phaseOrigin = 0
                } else {
                    // Center the phase so the displacement spreads to both sides.
                    phaseOrigin = phase[width / 2] - Double(width / 2) / pitch
                }
                let firstCycle = Int(floor(phase[0] - phaseOrigin)) - 1
                let lastCycle = Int(ceil(phase[width] - phaseOrigin))
                var column = 0
                for cycle in firstCycle...lastCycle {
                    for (motif, stamp) in zip(band.motifs, bandStamps) {
                        let target = phaseOrigin + Double(cycle) + motif.centerX / Double(self.width)
                        let x: Double
                        if target < phase[0] {
                            x = (target - phase[0]) / (phase[1] - phase[0])
                        } else {
                            while column + 1 < width && phase[column + 1] < target { column += 1 }
                            x = Double(column) + (target - phase[column]) / (phase[column + 1] - phase[column])
                        }
                        // Treat inverse-phase floating-point noise as the same half-pixel tie in every frame.
                        let centerX = lockBackground ? (x * 1_000_000).rounded() / 1_000_000 : x
                        let left = Int((centerX - Double(stamp.width) / 2).rounded())
                        let centerY = band.centerY * nominalScale + (motif.centerY - band.centerY) * motifScale
                        let top = tileTop + Int((centerY - Double(stamp.height) / 2).rounded())
                        Self.copy(stamp, to: pixels, width: width, height: height, left: left, top: top)
                    }
                }
            }
        }
        return try Stereogram.image(from: output)
    }

    private static func anchor(_ phase: inout [Double], to repeatWidth: Int, occupied: [Bool]) {
        let pitch = Double(repeatWidth)
        let maximumMargin = repeatWidth * 2
        let regions = occupiedRanges(occupied, minimumGap: maximumMargin)
        var cycles = 0.0
        var cursor = 0

        for region in regions {
            let start = region.lowerBound
            let end = region.upperBound
            let startPhase = phase[start]
            let excess = phase[end] - startPhase - Double(region.count) / pitch
            let wholeCycles = excess.rounded()
            let correction = wholeCycles - excess
            // Bound the phase slope change while keeping shorter corrections close to the subject.
            let margin = max(1, Int(ceil(abs(correction) * pitch * 4)))
            let upper = min(phase.count, end + margin)

            for x in cursor..<start { phase[x] = Double(x) / pitch + cycles }
            for x in start..<upper {
                if x <= end {
                    phase[x] += Double(start) / pitch + cycles - startPhase
                } else {
                    let baseline = Double(x) / pitch + cycles
                    phase[x] = baseline + excess + correction * ease(Double(x - end) / Double(margin))
                }
            }
            // Rejoin in the background so crossing a half-cycle never shifts the whole foreground.
            cycles += wholeCycles
            cursor = upper
        }
        for x in cursor..<phase.count { phase[x] = Double(x) / pitch + cycles }
    }

    private static func ease(_ fraction: Double) -> Double {
        fraction * fraction * (3 - 2 * fraction)
    }

    private static func occupiedRanges(_ occupied: [Bool], minimumGap: Int) -> [Range<Int>] {
        guard let first = occupied.firstIndex(of: true) else { return [] }
        var ranges: [Range<Int>] = []
        var start = first
        var previous = first
        for index in (first + 1)..<occupied.count where occupied[index] {
            if index - previous - 1 >= minimumGap {
                ranges.append(start..<(previous + 1))
                start = index
            }
            previous = index
        }
        ranges.append(start..<(previous + 1))
        return ranges
    }

    private static func stamp(_ image: CGImage, scale: Double) throws -> Stamp {
        let width = max(1, Int((Double(image.width) * scale).rounded(.down)))
        let height = max(1, Int((Double(image.height) * scale).rounded(.down)))
        let bitmap = try Stereogram.bitmap(width: width, height: height)
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try Stereogram.pixelBuffer(of: bitmap)
        defer { withExtendedLifetime(bitmap) {} }
        return Stamp(width: width, height: height,
                     pixels: Array(UnsafeBufferPointer(start: pixels, count: width * height)))
    }

    private static func copy(_ stamp: Stamp, to pixels: UnsafeMutablePointer<UInt32>, width: Int, height: Int,
                             left: Int, top: Int) {
        let startX = max(0, left)
        let endX = min(width, left + stamp.width)
        let startY = max(0, top)
        let endY = min(height, top + stamp.height)
        guard startX < endX, startY < endY else { return }
        stamp.pixels.withUnsafeBufferPointer { source in
            for y in startY..<endY {
                let row = source.baseAddress! + (y - top) * stamp.width
                (pixels + y * width + startX).update(from: row + startX - left, count: endX - startX)
            }
        }
    }
}
