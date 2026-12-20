import SwiftUI

struct DepthStroke: Equatable, Sendable {
    var points: [CGPoint]
    var width: Double
    var depth: Double

    func outline(in size: CGSize) -> CGPath {
        let diameter = width * size.width
        let path = CGMutablePath()
        let start = CGPoint(x: points[0].x * size.width, y: points[0].y * size.height)
        if points.count == 1 {
            path.addEllipse(in: CGRect(x: start.x - diameter / 2, y: start.y - diameter / 2,
                                       width: diameter, height: diameter))
            return path
        }
        path.move(to: start)
        for point in points.dropFirst() {
            path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height))
        }
        return path.copy(strokingWithWidth: diameter, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }

    static func rasterize(_ strokes: [DepthStroke], base: CGImage? = nil, width: Int, height: Int) throws -> [Float] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                throw WorkspaceError.imageCreation
            }
            let size = CGSize(width: width, height: height)
            if let base {
                context.interpolationQuality = .high
                context.draw(base, in: fit(base, in: size))
            }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            for stroke in strokes {
                context.addPath(stroke.outline(in: size))
                context.setFillColor(gray: stroke.depth, alpha: 1)
                context.fillPath()
            }
        }
        return bytes.map { Float($0) / 255 }
    }

    static func fit(_ image: CGImage, in size: CGSize) -> CGRect {
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }
}

enum DepthImageEdit {
    case importGrayscale
    case invert
    case smooth

    func apply(to image: CGImage) throws -> CGImage {
        let scale = min(1, 1200 / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var gray = [UInt8](repeating: 0, count: width * height)
        try gray.withUnsafeMutableBytes { pixels in
            guard let context = CGContext(data: pixels.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw WorkspaceError.imageCreation
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        switch self {
        case .importGrayscale: break
        case .invert: gray = gray.map { 255 - $0 }
        case .smooth:
            // A small binomial blur softens steps while preserving the depth range.
            var horizontal = [Int](repeating: 0, count: gray.count)
            for y in 0..<height {
                try Task.checkCancellation()
                let row = y * width
                for x in 0..<width {
                    horizontal[row + x] = Int(gray[row + max(0, x - 1)]) + 2 * Int(gray[row + x])
                        + Int(gray[row + min(width - 1, x + 1)])
                }
            }
            for y in 0..<height {
                try Task.checkCancellation()
                let previous = max(0, y - 1) * width
                let next = min(height - 1, y + 1) * width
                for x in 0..<width {
                    let index = y * width + x
                    gray[index] = UInt8((horizontal[previous + x] + 2 * horizontal[index] + horizontal[next + x] + 8) / 16)
                }
            }
        }
        return try depthImage(Data(gray), width: width, height: height)
    }
}

func depthImage(_ pixels: Data, width: Int, height: Int) throws -> CGImage {
    guard let provider = CGDataProvider(data: pixels as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                              bitsPerPixel: 8, bytesPerRow: width,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                              provider: provider, decode: nil, shouldInterpolate: true,
                              intent: .defaultIntent) else {
        throw WorkspaceError.imageCreation
    }
    return image
}

func warningOverlay(_ opacity: [UInt8], width: Int, height: Int) throws -> CGImage {
    var pixels = [UInt8](repeating: 0, count: opacity.count * 4)
    for (index, alpha) in opacity.enumerated() {
        let byte = index * 4
        pixels[byte] = alpha
        pixels[byte + 1] = alpha / 2
        pixels[byte + 2] = alpha / 6
        pixels[byte + 3] = alpha
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                              bitsPerPixel: 32, bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: true,
                              intent: .defaultIntent) else {
        throw WorkspaceError.imageCreation
    }
    return image
}

struct DrawCanvas: View {
    @Binding var strokes: [DepthStroke]
    var base: CGImage? = nil
    let brushWidth: Double
    let brushDepth: Double

    @State private var activeStroke: DepthStroke?
    @State private var pointer: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
                if let base {
                    let image = Image(decorative: base, scale: 1, orientation: .up).interpolation(.high)
                    context.draw(image, in: DepthStroke.fit(base, in: size))
                }
                for stroke in strokes {
                    context.fill(Path(stroke.outline(in: size)), with: .color(Color(white: stroke.depth)))
                }
                if let activeStroke {
                    context.fill(Path(activeStroke.outline(in: size)),
                                 with: .color(Color(white: activeStroke.depth)))
                }
                if let pointer {
                    let diameter = brushWidth * size.width
                    let bounds = CGRect(x: pointer.x - diameter / 2, y: pointer.y - diameter / 2,
                                        width: diameter, height: diameter)
                    let circle = Path(ellipseIn: bounds)
                    context.stroke(circle, with: .color(.black), lineWidth: 3)
                    context.stroke(circle, with: .color(.white), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): pointer = location
                case .ended: pointer = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        trackStroke(value, in: size)
                    }
                    .onEnded { value in
                        trackStroke(value, in: size)
                        if let activeStroke {
                            strokes.append(activeStroke)
                        }
                        activeStroke = nil
                    }
            )
        }
        .clipped()
        .accessibilityLabel("深度绘制画布")
    }

    private func trackStroke(_ value: DragGesture.Value, in size: CGSize) {
        if activeStroke == nil {
            let start = CGPoint(x: value.startLocation.x / size.width, y: value.startLocation.y / size.height)
            activeStroke = DepthStroke(points: [start], width: brushWidth, depth: brushDepth)
        }
        let point = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
        if activeStroke?.points.last != point {
            activeStroke?.points.append(point)
        }
    }
}
