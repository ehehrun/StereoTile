import CoreGraphics
import Foundation
import Metal

// RenderWorker serializes access to the command queue and the reusable render targets.
final class MetalDepthRenderer {
    private static let groupWidth = 128
    private static let verticesPerGroup = groupWidth * 8
    private static let projectionBytes = 48
    private static let boundsBytes = 32

    fileprivate struct Chunk {
        let vertices: any MTLBuffer
        let vertexCount: Int
        let groupCount: Int
        let groupOffset: Int
    }

    struct Mesh {
        fileprivate let chunks: [Chunk]
        fileprivate let partialBounds: any MTLBuffer
        fileprivate let groupCount: UInt32
    }

    private struct Vertex {
        let x: Float
        let y: Float
        let z: Float
    }

    private struct Uniforms {
        let rotation: SIMD4<Float>
        let targetSize: SIMD2<Float>
        let scale: Float
        var vertexCount: UInt32 = 0
        var partialOffset: UInt32 = 0
        let padding0: UInt32 = 0
        let padding1: UInt32 = 0
        let padding2: UInt32 = 0
    }

    private struct Frame {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let color: any MTLTexture
        let depth: any MTLTexture
        let readback: any MTLBuffer
    }

    private enum Failure: LocalizedError {
        case shaderResource
        case pipeline
        case allocation
        case command

        var errorDescription: String? {
            switch self {
            case .shaderResource: "缺少 Metal 深度预览着色器。"
            case .pipeline: "无法创建 Metal 深度预览管线。"
            case .allocation: "无法为 Metal 深度预览分配资源。"
            case .command: "Metal 深度预览渲染未完成。"
            }
        }
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let partialPipeline: any MTLComputePipelineState
    private let finalPipeline: any MTLComputePipelineState
    private let renderPipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let projection: any MTLBuffer
    private var frame: Frame?

    init(device: any MTLDevice, shaderURL: URL? = nil) throws {
        guard let url = shaderURL ?? Bundle.main.url(forResource: "MetalDepthShaders", withExtension: "metal") else {
            throw Failure.shaderResource
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        guard let partial = library.makeFunction(name: "depthBoundsPartial"),
              let final = library.makeFunction(name: "depthBoundsFinal"),
              let vertex = library.makeFunction(name: "depthVertex"),
              let fragment = library.makeFunction(name: "depthFragment"),
              let queue = device.makeCommandQueue() else {
            throw Failure.pipeline
        }
        let partialPipeline = try device.makeComputePipelineState(function: partial)
        let finalPipeline = try device.makeComputePipelineState(function: final)
        guard partialPipeline.maxTotalThreadsPerThreadgroup >= Self.groupWidth,
              finalPipeline.maxTotalThreadsPerThreadgroup >= Self.groupWidth else {
            throw Failure.pipeline
        }
        let render = MTLRenderPipelineDescriptor()
        render.vertexFunction = vertex
        render.fragmentFunction = fragment
        render.colorAttachments[0].pixelFormat = .r8Unorm
        render.depthAttachmentPixelFormat = .depth32Float
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .greater
        depth.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depth),
              let projection = device.makeBuffer(length: Self.projectionBytes, options: .storageModePrivate) else {
            throw Failure.allocation
        }
        self.device = device
        self.queue = queue
        self.partialPipeline = partialPipeline
        self.finalPipeline = finalPipeline
        self.renderPipeline = try device.makeRenderPipelineState(descriptor: render)
        self.depthState = depthState
        self.projection = projection
    }

    func makeMesh(_ triangles: [Triangle]) throws -> Mesh {
        let bounds = try DepthRenderer.RotationBounds(triangles)
        let bytesPerTriangle = MemoryLayout<Vertex>.stride * 3
        let maxTriangles = min(device.maxBufferLength / bytesPerTriangle, Int(UInt32.max) / 3)
        guard maxTriangles > 0 else { throw Failure.allocation }
        let storage: MTLResourceOptions = device.hasUnifiedMemory ? .storageModeShared : .storageModeManaged
        var chunks: [Chunk] = []
        var groupOffset = 0
        var start = 0
        while start < triangles.count {
            let triangleCount = min(maxTriangles, triangles.count - start)
            let vertexCount = triangleCount * 3
            let byteCount = triangleCount * bytesPerTriangle
            guard let buffer = device.makeBuffer(length: byteCount, options: storage) else {
                throw Failure.allocation
            }
            let vertices = buffer.contents().bindMemory(to: Vertex.self, capacity: vertexCount)
            func normalized(_ position: SIMD3<Float>) -> Vertex {
                let point = (SIMD3<Double>(position) - bounds.center) / bounds.diameter
                return Vertex(x: Float(point.x), y: Float(point.y), z: Float(point.z))
            }
            for index in 0..<triangleCount {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                let triangle = triangles[start + index]
                let vertex = index * 3
                (vertices + vertex).initialize(to: normalized(triangle.a))
                (vertices + vertex + 1).initialize(to: normalized(triangle.b))
                (vertices + vertex + 2).initialize(to: normalized(triangle.c))
            }
            if storage == .storageModeManaged { buffer.didModifyRange(0..<byteCount) }
            let groupCount = (vertexCount + Self.verticesPerGroup - 1) / Self.verticesPerGroup
            chunks.append(Chunk(vertices: buffer, vertexCount: vertexCount,
                                groupCount: groupCount, groupOffset: groupOffset))
            groupOffset += groupCount
            start += triangleCount
        }
        guard let groupCount = UInt32(exactly: groupOffset),
              let partialBounds = device.makeBuffer(length: groupOffset * Self.boundsBytes,
                                                    options: .storageModePrivate) else {
            throw Failure.allocation
        }
        return Mesh(chunks: chunks, partialBounds: partialBounds, groupCount: groupCount)
    }

    func render(_ mesh: Mesh, width: Int, height: Int, yaw: Double, pitch: Double, scale: Double) throws -> CGImage {
        guard width > 0, height > 0, yaw.isFinite, pitch.isFinite, (0 < scale && scale <= 1) else {
            throw DepthError.invalidSettings
        }
        try Task.checkCancellation()
        let target = try frame(width: width, height: height)
        let yaw = yaw.truncatingRemainder(dividingBy: 360) * .pi / 180
        let pitch = pitch.truncatingRemainder(dividingBy: 360) * .pi / 180
        let uniforms = Uniforms(
            rotation: SIMD4(Float(sin(yaw)), Float(cos(yaw)), Float(sin(pitch)), Float(cos(pitch))),
            targetSize: SIMD2(Float(width), Float(height)), scale: Float(scale)
        )
        guard let command = queue.makeCommandBuffer() else { throw Failure.command }
        try encodeProjection(mesh, uniforms: uniforms, into: command)
        try encodeDepth(mesh, target: target, into: command)
        guard let blit = command.makeBlitCommandEncoder() else { throw Failure.command }
        blit.copy(from: target.color, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: target.readback, destinationOffset: 0, destinationBytesPerRow: target.bytesPerRow,
                  destinationBytesPerImage: target.bytesPerRow * height)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            if let error = command.error { throw error }
            throw Failure.command
        }
        try Task.checkCancellation()

        let bytes = target.readback.contents()
        var pixels = Data(count: width * height)
        pixels.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            for row in 0..<height {
                memcpy(destination.baseAddress! + row * width, bytes + row * target.bytesPerRow, width)
            }
        }
        guard pixels.contains(where: { $0 > 0 }) else { throw DepthError.edgeOnGeometry }
        return try depthImage(pixels, width: width, height: height)
    }

    private func encodeProjection(_ mesh: Mesh, uniforms: Uniforms, into command: any MTLCommandBuffer) throws {
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure.command }
        let groupSize = MTLSize(width: Self.groupWidth, height: 1, depth: 1)
        encoder.setComputePipelineState(partialPipeline)
        encoder.setBuffer(mesh.partialBounds, offset: 0, index: 2)
        var parameters = uniforms
        for chunk in mesh.chunks {
            parameters.vertexCount = UInt32(chunk.vertexCount)
            parameters.partialOffset = UInt32(chunk.groupOffset)
            encoder.setBuffer(chunk.vertices, offset: 0, index: 0)
            encoder.setBytes(&parameters, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.dispatchThreadgroups(MTLSize(width: chunk.groupCount, height: 1, depth: 1),
                                         threadsPerThreadgroup: groupSize)
        }
        encoder.endEncoding()

        guard let reduction = command.makeComputeCommandEncoder() else { throw Failure.command }
        reduction.setComputePipelineState(finalPipeline)
        reduction.setBuffer(mesh.partialBounds, offset: 0, index: 0)
        var count = mesh.groupCount
        reduction.setBytes(&count, length: MemoryLayout<UInt32>.size, index: 1)
        reduction.setBuffer(projection, offset: 0, index: 2)
        reduction.setBytes(&parameters, length: MemoryLayout<Uniforms>.stride, index: 3)
        reduction.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: groupSize)
        reduction.endEncoding()
    }

    private func encodeDepth(_ mesh: Mesh, target: Frame, into command: any MTLCommandBuffer) throws {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target.color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.depthAttachment.texture = target.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 0
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw Failure.command }
        encoder.setRenderPipelineState(renderPipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setVertexBuffer(projection, offset: 0, index: 2)
        for chunk in mesh.chunks {
            encoder.setVertexBuffer(chunk.vertices, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: chunk.vertexCount)
        }
        encoder.endEncoding()
    }

    private func frame(width: Int, height: Int) throws -> Frame {
        if let frame, frame.width == width, frame.height == height { return frame }
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm,
                                                                       width: width, height: height, mipmapped: false)
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                       width: width, height: height, mipmapped: false)
        for descriptor in [colorDescriptor, depthDescriptor] {
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
        }
        // Align rows for a texture-to-buffer blit on both unified and discrete GPUs.
        let bytesPerRow = (width + 255) & ~255
        let (byteCount, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !overflow, byteCount <= device.maxBufferLength,
              let color = device.makeTexture(descriptor: colorDescriptor),
              let depth = device.makeTexture(descriptor: depthDescriptor),
              let readback = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            throw Failure.allocation
        }
        let target = Frame(width: width, height: height, bytesPerRow: bytesPerRow,
                           color: color, depth: depth, readback: readback)
        frame = target
        return target
    }
}
