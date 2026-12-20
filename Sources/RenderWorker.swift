import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

enum Subject: Equatable, Sendable {
    case text(String, extrusion: Double)
    case stl(Data)
    case drawing([DepthStroke], base: CGImage? = nil)
}

struct DepthSettings: Equatable, Sendable {
    let subject: Subject
    let yaw: Double
    let pitch: Double
    let scale: Double
}

struct RenderSettings: Equatable, Sendable {
    let depth: DepthSettings
    let texture: CGImage?
    let textureSize: Int
    let repeatFraction: Double
    var relief: Double
    var direction = StereoDirection.parallel
    var preserveMotifs = false

    func repeatWidth(for width: Int) -> Int {
        Int((repeatFraction * Double(width)).rounded())
    }
}

struct RenderedPreview: Sendable {
    let image: CGImage
    let depth: CGImage
    let repeatFraction: Double
}

struct Turntable: Equatable, Sendable {
    static let frameRate = 12
    var start: Double
    var end: Double
    var seconds = 4

    var frameCount: Int { seconds * Self.frameRate }
    var fullTurn: Bool { abs(abs(end - start) - 360) < 1e-7 }
    var poseCount: Int { fullTurn ? frameCount : frameCount / 2 + 1 }

    func poseIndex(for frame: Int) -> Int {
        fullTurn ? frame : min(frame, frameCount - frame)
    }

    func yaw(at frame: Int) -> Double {
        let phase = Double(poseIndex(for: frame)) / Double(frameCount)
        let fraction = fullTurn ? phase : (1 - cos(phase * 2 * .pi)) / 2
        return start + (end - start) * fraction
    }

    func gifDelay(at frame: Int) -> TimeInterval {
        // Quantize the timestamps to GIF hundredths while keeping the full loop duration.
        let first = (100 * frame + Self.frameRate / 2) / Self.frameRate
        let next = (100 * (frame + 1) + Self.frameRate / 2) / Self.frameRate
        return Double(next - first) / 100
    }
}

struct QualityCheck: Sendable {
    let texture: CGImage
    let current: CGImage
    let softer: CGImage
    let suggestedRelief: Double
    let seamRatio: Double
    let textureDetail: Double
    let shift: Int
    let sharpRows: Int
    let abruptEdges: CGImage
}

enum WorkspaceError: LocalizedError {
    case imageCreation
    case pngEncoding
    case gifEncoding
    case animationRequiresMesh
    case saveLocation
    case unsupportedMotifTexture

    var errorDescription: String? {
        switch self {
        case .imageCreation: "无法创建深度图。"
        case .pngEncoding: "无法编码 PNG。"
        case .gifEncoding: "无法编码 GIF 动画。"
        case .animationRequiresMesh: "旋转动画需要文字或 STL 模型。"
        case .saveLocation: "无法获取文件的保存位置。"
        case .unsupportedMotifTexture: "这张纹理缺少分隔图案的留白，无法按完整图案排布。"
        }
    }
}

actor RenderWorker {
    static let previewWidth = 1200
    static let previewHeight = 800
    private static let metalFaceThreshold = 100_000

    private var meshCache: (subject: Subject, triangles: [Triangle])?
    private var depthCache: (settings: DepthSettings, width: Int, height: Int, values: [Float])?
    private var textureCache: (size: Int, image: CGImage)?
    private var motifCache: (texture: CGImage, prepared: MotifStereogram)?
    private lazy var metalDevice = MTLCreateSystemDefaultDevice()
    private var metalDepthRenderer: MetalDepthRenderer?
    private var metalMeshCache: (subject: Subject, mesh: MetalDepthRenderer.Mesh)?

    func importSTL(from url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()
        meshCache = (.stl(data), try DepthRenderer.loadSTL(data))
        metalMeshCache = nil
        return data
    }

    func importImage(from url: URL) throws -> CGImage {
        try TextureCrop.loadImage(at: url)
    }

    func inspect(_ image: CGImage, repeatWidth: Int?, direction: StereoDirection = .parallel)
        throws -> (depth: CGImage, repeatWidth: Int, uncertainty: CGImage) {
        try Task.checkCancellation()
        let period = try repeatWidth ?? StereogramInspector.estimatePeriod(in: image)
        let result = try StereogramInspector.analyze(image, repeatWidth: period, direction: direction)
        return (result.depth, period, result.uncertainty)
    }

    func preview(_ settings: RenderSettings) throws -> RenderedPreview {
        let width = Self.previewWidth
        let height = Self.previewHeight
        let (image, depth) = try render(settings, width: width, height: height)
        let gray = try makeDepthPreview(depth, width: width, height: height)
        return RenderedPreview(image: image, depth: gray,
                               repeatFraction: Double(settings.repeatWidth(for: width)) / Double(width))
    }

    func interactiveDepthPreview(_ settings: DepthSettings) throws -> CGImage {
        let width = Self.previewWidth / 2
        let height = Self.previewHeight / 2
        try Task.checkCancellation()
        if case .stl = settings.subject, let device = metalDevice {
            let triangles = try mesh(for: settings.subject)
            if triangles.count >= Self.metalFaceThreshold {
                let renderer: MetalDepthRenderer
                if let metalDepthRenderer {
                    renderer = metalDepthRenderer
                } else {
                    renderer = try MetalDepthRenderer(device: device)
                    metalDepthRenderer = renderer
                }
                let metalMesh: MetalDepthRenderer.Mesh
                if let cached = metalMeshCache, cached.subject == settings.subject {
                    metalMesh = cached.mesh
                } else {
                    metalMesh = try renderer.makeMesh(triangles)
                    metalMeshCache = (settings.subject, metalMesh)
                }
                return try renderer.render(metalMesh, width: width, height: height, yaw: settings.yaw,
                                           pitch: settings.pitch, scale: settings.scale)
            }
        }
        let depth = try depths(for: settings, width: width, height: height)
        return try makeDepthPreview(depth, width: width, height: height)
    }

    private func makeDepthPreview(_ depth: [Float], width: Int, height: Int) throws -> CGImage {
        try Task.checkCancellation()
        return try depthImage(Data(depth.map { UInt8(($0 * 255).rounded()) }), width: width, height: height)
    }

    func export(_ settings: RenderSettings, width: Int, height: Int, to url: URL) throws {
        let (image, _) = try render(settings, width: width, height: height)
        try exportPNG(image, to: url)
    }

    func exportPNG(_ image: CGImage, to url: URL) throws {
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw WorkspaceError.pngEncoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw WorkspaceError.pngEncoding
        }
        try (data as Data).write(to: url, options: .atomic)
    }

    func practice(for settings: RenderSettings, relief: Double = 0.22) throws -> CGImage {
        let width = Self.previewWidth
        let height = Self.previewHeight
        var depth = [Float](repeating: 0, count: width * height)
        let radius = height / 4
        for y in (height / 2 - radius)..<(height / 2 + radius) {
            try Task.checkCancellation()
            for x in (width / 2 - radius)..<(width / 2 + radius) {
                let dx = Double(x - width / 2)
                let dy = Double(y - height / 2)
                let squared = (dx * dx + dy * dy) / Double(radius * radius)
                if squared < 1 { depth[y * width + x] = Float(0.42 + 0.55 * sqrt(1 - squared)) }
            }
        }
        return try Stereogram.render(depth: depth, width: width, height: height,
                                     texture: Stereogram.defaultTexture(), repeatWidth: settings.repeatWidth(for: width),
                                     relief: relief, direction: settings.direction)
    }

    func editDepthImage(_ image: CGImage, edit: DepthImageEdit) throws -> CGImage {
        try edit.apply(to: image)
    }

    func checkQuality(_ settings: RenderSettings, outputWidth: Int) throws -> QualityCheck {
        let width = 660
        let height = 440
        let depth = try depths(for: settings.depth, width: width, height: height)
        let texture = try self.texture(for: settings)
        let period = settings.repeatWidth(for: width)
        let reduced = (settings.relief * 70).rounded(.down) / 100
        let current = try stereogram(settings, depth: depth, width: width, height: height, texture: texture)
        var softerSettings = settings
        softerSettings.relief = reduced
        let softer = try stereogram(softerSettings, depth: depth, width: width, height: height, texture: texture)
        let maximum = depth.max()!
        let outputPeriod = Float(settings.repeatWidth(for: outputWidth))
        let near = Stereogram.separation(for: maximum, period: outputPeriod, relief: settings.relief,
                                        direction: settings.direction)
        let shift = Int(abs(near - outputPeriod).rounded())
        let stepThreshold = max(3, period / 14)
        var sharpRows = 0
        var abrupt = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            try Task.checkCancellation()
            let row = y * width
            var last = Stereogram.separation(for: depth[row], period: Float(period), relief: settings.relief,
                                             direction: settings.direction)
            var marked = false
            for x in 1..<width {
                let separation = Stereogram.separation(for: depth[row + x], period: Float(period),
                                                      relief: settings.relief, direction: settings.direction)
                if abs(separation - last) >= Float(stepThreshold) {
                    marked = true
                    for position in max(0, x - 2)...min(width - 1, x + 2) {
                        abrupt[row + position] = 220
                    }
                }
                last = separation
            }
            if marked { sharpRows += 1 }
        }
        let intensity = try Self.textureContrast(texture)
        return try QualityCheck(texture: texture, current: current, softer: softer, suggestedRelief: reduced,
                                seamRatio: intensity.seamRatio, textureDetail: intensity.detail, shift: shift,
                                sharpRows: (sharpRows * 100 + height / 2) / height,
                                abruptEdges: warningOverlay(abrupt, width: width, height: height))
    }

    func animationPreview(_ settings: RenderSettings, motion: Turntable) throws -> [CGImage] {
        let triangles = try animationMesh(for: settings.depth.subject)
        let bounds = try DepthRenderer.RotationBounds(triangles)
        let texture = try self.texture(for: settings)
        let poses = try (0..<motion.poseCount).map { frame in
            try animationFrame(settings, mesh: triangles, bounds: bounds, texture: texture,
                               yaw: motion.yaw(at: frame), width: 432)
        }
        return (0..<motion.frameCount).map { poses[motion.poseIndex(for: $0)] }
    }

    func exportAnimation(_ settings: RenderSettings, motion: Turntable, to url: URL,
                         progress: @Sendable (Double) async -> Void) async throws {
        let triangles = try animationMesh(for: settings.depth.subject)
        let bounds = try DepthRenderer.RotationBounds(triangles)
        let texture = try self.texture(for: settings)
        let data = NSMutableData()
        guard let gif = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString,
                                                          motion.frameCount, nil) else {
            throw WorkspaceError.gifEncoding
        }
        CGImageDestinationSetProperties(gif, [kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFLoopCount: 0,
            kCGImagePropertyGIFHasGlobalColorMap: true
        ]] as CFDictionary)
        for frame in 0..<motion.frameCount {
            try Task.checkCancellation()
            let image = try animationFrame(settings, mesh: triangles, bounds: bounds, texture: texture,
                                           yaw: motion.yaw(at: frame), width: 720)
            let delay = motion.gifDelay(at: frame)
            let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                                   kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary
            CGImageDestinationAddImage(gif, image, frameProperties)
            await progress(Double(frame + 1) / Double(motion.frameCount))
        }
        guard CGImageDestinationFinalize(gif) else { throw WorkspaceError.gifEncoding }
        try Task.checkCancellation()
        try (data as Data).write(to: url, options: .atomic)
    }

    private func animationMesh(for subject: Subject) throws -> [Triangle] {
        if case .drawing = subject { throw WorkspaceError.animationRequiresMesh }
        return try mesh(for: subject)
    }

    private func animationFrame(_ settings: RenderSettings, mesh: [Triangle], bounds: DepthRenderer.RotationBounds,
                                texture: CGImage, yaw: Double, width: Int) throws -> CGImage {
        let height = width * 2 / 3
        let depth = try DepthRenderer.render(mesh, width: width, height: height, yaw: yaw, pitch: settings.depth.pitch,
                                             scale: settings.depth.scale, rotationBounds: bounds)
        return try stereogram(settings, depth: depth, width: width, height: height, texture: texture,
                              lockBackground: true)
    }

    private static func textureContrast(_ texture: CGImage) throws -> (seamRatio: Double, detail: Double) {
        let size = min(64, texture.width, texture.height)
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw WorkspaceError.imageCreation
        }
        let area = CGRect(x: 0, y: 0, width: size, height: size)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(area)
        context.interpolationQuality = .none
        context.draw(texture, in: area)
        defer { withExtendedLifetime(context) {} }
        func distance(_ a: Int, _ b: Int) -> Int {
            (0..<3).reduce(0) { sum, color in
                sum + abs(Int(bytes[a * 4 + color]) - Int(bytes[b * 4 + color]))
            }
        }
        var adjacent = 0
        var across = 0
        var down = 0
        for y in 0..<size {
            across += distance(y * size, y * size + size - 1)
            down += distance(y, (size - 1) * size + y)
            for x in 0..<size {
                let index = y * size + x
                if x > 0 { adjacent += distance(index - 1, index) }
                if y > 0 { adjacent += distance(index - size, index) }
            }
        }
        let detail = Double(adjacent) / Double(max(1, 2 * size * (size - 1)) * 3)
        let seam = Double(max(across, down)) / Double(size * 3)
        return (seam / max(detail, 1), detail)
    }

    private func render(_ settings: RenderSettings, width: Int, height: Int) throws -> (CGImage, [Float]) {
        try Task.checkCancellation()
        let depth = try depths(for: settings.depth, width: width, height: height)
        try Task.checkCancellation()
        let image = try stereogram(settings, depth: depth, width: width, height: height, texture: texture(for: settings))
        return (image, depth)
    }

    private func stereogram(_ settings: RenderSettings, depth: [Float], width: Int, height: Int,
                            texture: CGImage, lockBackground: Bool = false) throws -> CGImage {
        let period = settings.repeatWidth(for: width)
        if settings.preserveMotifs {
            let prepared: MotifStereogram
            if let cached = motifCache, cached.texture == texture {
                prepared = cached.prepared
            } else {
                guard let motifs = try MotifStereogram(texture: texture) else {
                    throw WorkspaceError.unsupportedMotifTexture
                }
                motifCache = (texture, motifs)
                prepared = motifs
            }
            return try prepared.render(depth: depth, width: width, height: height, repeatWidth: period,
                                       relief: settings.relief, direction: settings.direction, lockBackground: lockBackground)
        }
        return try Stereogram.render(depth: depth, width: width, height: height, texture: texture,
                                     repeatWidth: period, relief: settings.relief, direction: settings.direction,
                                     lockBackground: lockBackground)
    }

    private func texture(for settings: RenderSettings) throws -> CGImage {
        if let customTexture = settings.texture {
            return customTexture
        } else if let cached = textureCache, cached.size == settings.textureSize {
            return cached.image
        } else {
            let prepared = try Stereogram.defaultTexture(size: settings.textureSize)
            textureCache = (settings.textureSize, prepared)
            return prepared
        }
    }

    private func depths(for settings: DepthSettings, width: Int, height: Int) throws -> [Float] {
        if let cached = depthCache, cached.settings == settings,
           cached.width == width, cached.height == height {
            return cached.values
        }

        let values: [Float]
        switch settings.subject {
        case .drawing(let strokes, let base):
            values = try DepthStroke.rasterize(strokes, base: base, width: width, height: height)
        case .text, .stl:
            let triangles = try mesh(for: settings.subject)
            try Task.checkCancellation()
            values = try DepthRenderer.render(triangles, width: width, height: height,
                                              yaw: settings.yaw, pitch: settings.pitch, scale: settings.scale)
        }
        depthCache = (settings, width, height, values)
        return values
    }

    private func mesh(for subject: Subject) throws -> [Triangle] {
        if let cached = meshCache, cached.subject == subject {
            return cached.triangles
        }
        let triangles: [Triangle]
        switch subject {
        case .text(let text, let extrusion):
            triangles = try DepthRenderer.mesh(for: text, extrusion: extrusion)
        case .stl(let data):
            triangles = try DepthRenderer.loadSTL(data)
        case .drawing:
            preconditionFailure("A depth drawing has no triangle mesh.")
        }
        meshCache = (subject, triangles)
        return triangles
    }
}
