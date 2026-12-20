import CoreGraphics
import ImageIO
import SwiftUI

struct TextureCrop: View {
    typealias Selection = (center: CGPoint, zoom: CGFloat)

    nonisolated static let sizes = [16, 32, 64, 128, 256]

    private let image: CGImage
    private let onApply: (CGImage, Selection) -> Void
    private let previewSide: CGFloat = 360

    @Environment(\.dismiss) private var dismiss
    @GestureState private var dragTranslation: CGSize = .zero
    @State private var textureSize: Int
    @State private var center: CGPoint
    @State private var zoom: CGFloat

    init(
        image: CGImage,
        textureSize: Int,
        selection: Selection? = nil,
        onApply: @escaping (CGImage, Selection) -> Void
    ) {
        self.image = image
        self.onApply = onApply
        let selection = selection ?? (
            center: CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2),
            zoom: 1
        )
        _textureSize = State(initialValue: textureSize)
        _center = State(initialValue: selection.center)
        _zoom = State(initialValue: selection.zoom)
    }

    var body: some View {
        let cropped = image.cropping(to: cropRect)
        let texture = cropped.flatMap { Self.makeTexture(from: $0, size: textureSize) }

        VStack(alignment: .leading, spacing: 20) {
            Text("裁剪纹理图片")
                .font(.title2.weight(.semibold))

            HStack(alignment: .top, spacing: 24) {
                cropViewer(cropped)

                VStack(alignment: .leading, spacing: 16) {
                    Text("拖动图片调整位置，缩放改变裁剪范围。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if shortestSide > 1 {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("裁剪缩放")
                                Spacer()
                                Text("\(zoom, format: .number.precision(.fractionLength(1)))×")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $zoom, in: 1...min(16, shortestSide)) {
                                Text("裁剪缩放")
                            }
                            .labelsHidden()
                        }
                    }

                    Picker("图片分辨率", selection: $textureSize) {
                        ForEach(Self.sizes, id: \.self) { size in
                            Text("\(size) × \(size)").tag(size)
                        }
                    }

                    if let texture {
                        Image(texture, scale: 1, label: Text("纹理预览"))
                            .resizable()
                            .interpolation(.none)
                            .frame(width: 128, height: 128)
                            .background(.white)
                            .clipShape(.rect(cornerRadius: 8))
                    } else {
                        Text("无法生成纹理。")
                            .foregroundStyle(.red)
                    }

                    Button("重置裁剪") {
                        zoom = 1
                        center = CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2)
                    }
                }
                .frame(width: 200, alignment: .leading)
            }

            HStack(spacing: 12) {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("应用图片纹理") {
                    guard let texture else { return }
                    onApply(texture, (movedCenter(by: dragTranslation), zoom))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(texture == nil)
            }
        }
        .padding(24)
        .onChange(of: zoom) { _, _ in
            center = clampedCenter(center)
        }
    }

    nonisolated static func loadImage(at url: URL) throws -> CGImage {
        let hasScopedAccess = url.startAccessingSecurityScopedResource()
        defer { if hasScopedAccess { url.stopAccessingSecurityScopedResource() } }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "无法读取图片。请确认文件可打开且为受支持的图片格式。",
                NSURLErrorKey: url,
            ])
        }
        return image
    }

    nonisolated static func makeTexture(from image: CGImage, size: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        context.interpolationQuality = size < image.width ? .high : .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()
    }

    private var shortestSide: CGFloat { CGFloat(min(image.width, image.height)) }
    private var cropSide: CGFloat { (shortestSide / zoom).rounded(.down) }

    private var cropRect: CGRect {
        let center = movedCenter(by: dragTranslation)
        let radius = cropSide / 2
        return CGRect(
            x: (center.x - radius).rounded(),
            y: (center.y - radius).rounded(),
            width: cropSide,
            height: cropSide
        )
    }

    private func cropViewer(_ cropped: CGImage?) -> some View {
        let third = previewSide / 3

        return ZStack(alignment: .topLeading) {
            Color.white
            if let cropped {
                Image(decorative: cropped, scale: 1, orientation: .up)
                    .resizable()
                    .frame(width: previewSide, height: previewSide)
            }

            Path { path in
                for line in [third, third * 2] {
                    path.move(to: CGPoint(x: line, y: 0))
                    path.addLine(to: CGPoint(x: line, y: previewSide))
                    path.move(to: CGPoint(x: 0, y: line))
                    path.addLine(to: CGPoint(x: previewSide, y: line))
                }
            }
            .stroke(.white.opacity(0.7), lineWidth: 1)
            .shadow(color: .black.opacity(0.55), radius: 1)
            .allowsHitTesting(false)
        }
        .frame(width: previewSide, height: previewSide)
        .clipShape(.rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.primary.opacity(0.2))
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($dragTranslation) { value, translation, _ in
                translation = value.translation
            }
            .onEnded { value in
                center = movedCenter(by: value.translation)
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("裁剪范围")
    }

    private func movedCenter(by translation: CGSize) -> CGPoint {
        let scale = cropSide / previewSide
        return clampedCenter(CGPoint(
            x: center.x - translation.width * scale,
            y: center.y - translation.height * scale
        ))
    }

    private func clampedCenter(_ position: CGPoint) -> CGPoint {
        let radius = cropSide / 2
        return CGPoint(
            x: min(max(position.x, radius), CGFloat(image.width) - radius),
            y: min(max(position.y, radius), CGFloat(image.height) - radius)
        )
    }
}
