import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum InputMode: String, CaseIterable, Identifiable {
    case text = "文字"
    case stl = "STL"
    case draw = "绘制"
    case inspect = "检阅"

    var id: Self { self }
}

private enum CanvasMode: String, Identifiable {
    case draw = "画布"
    case stereo = "立体图"
    case depth = "深度图"
    case original = "原图"
    case compare = "对比"

    var id: Self { self }
}

private enum ImportKind {
    case stl
    case texture
    case stereogram
    case depthImage

    var contentTypes: [UTType] {
        switch self {
        case .stl: [UTType(filenameExtension: "stl", conformingTo: .data)!]
        case .texture, .stereogram, .depthImage: [.image]
        }
    }
}

private enum OutputSize: Int, CaseIterable, Identifiable {
    case standard = 1200
    case large = 1800
    case extraLarge = 3000

    var id: Self { self }
    var width: Int { rawValue }
    var height: Int { width * 2 / 3 }
    var title: String { "\(width) × \(height)" }
}

private enum TextureSource: Hashable {
    case noise
    case image
}

private struct CropRequest: Identifiable {
    let id = UUID()
    let image: CGImage
    let textureSize: Int
    let selection: TextureCrop.Selection?
}

private struct InspectionRequest: Equatable {
    let image: CGImage
    let repeatWidth: Int?
    let direction: StereoDirection
}

private enum CreationSheet: String, Identifiable {
    case quality
    case animation

    var id: Self { self }
}

struct WorkspaceView: View {
    private static let yawRange = -180.0...180.0
    private static let pitchRange = -90.0...90.0
    private static let scaleRange = 0.25...0.94

    @State private var worker = RenderWorker()
    @State private var inputMode = InputMode.text
    @State private var canvasMode = CanvasMode.stereo
    @State private var text = "立体"
    @State private var model: (name: String, data: Data)?
    @State private var extrusion = 0.24
    @State private var yaw = 16.0
    @State private var pitch = 10.0
    @State private var scale = 0.68

    @State private var strokes: [DepthStroke] = []
    @State private var brushWidth = 0.06
    @State private var brushDepth = 0.85
    @State private var erasing = false
    @State private var drawingBase: (filename: String, original: CGImage, image: CGImage)?

    @State private var inspectionFile: (name: String, image: CGImage)?
    @State private var automaticPeriod = true
    @State private var inspectionPeriod = 16.0
    @State private var inspected: (request: InspectionRequest, depth: CGImage, repeatWidth: Int, uncertainty: CGImage)?
    @State private var inspectionDirection = StereoDirection.parallel
    @State private var showUncertainty = false
    @State private var inspectionError: String?
    @State private var inspecting = false
    @State private var inspectionDropTargeted = false

    @State private var textureSource = TextureSource.noise
    @State private var textureSize = 16
    @State private var texture: CGImage?
    @State private var originalTexture: CGImage?
    @State private var textureSelection: TextureCrop.Selection?
    @State private var textureSupportsMotifs = false
    @State private var preserveMotifs = false
    @State private var repeatFraction = 0.08
    @State private var relief = 0.25
    @State private var direction = StereoDirection.parallel
    @State private var cropRequest: CropRequest?
    @State private var importKind = ImportKind.stl
    @State private var showingFileImporter = false
    @State private var importing = false

    @State private var preview: RenderedPreview?
    @State private var previewSettings: RenderSettings?
    @State private var previewError: String?
    @State private var rendering = false
    @State private var interactiveDepth: (subject: Subject, image: CGImage)?
    @State private var interactiveDepthError: String?
    @State private var pendingDepth: DepthSettings?
    @State private var interactiveDepthTask: Task<Void, Never>?
    @State private var showGuides = true
    @State private var outputSize = OutputSize.standard
    @State private var exporting = false
    @State private var message: String?
    @State private var creationSheet: CreationSheet?
    @State private var viewingWindow: NSWindow?

    private var settings: RenderSettings? {
        let subject: Subject
        switch inputMode {
        case .text:
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            subject = .text(text, extrusion: extrusion)
        case .stl:
            guard let model else { return nil }
            subject = .stl(model.data)
        case .draw:
            subject = .drawing(strokes, base: drawingBase?.image)
        case .inspect:
            return nil
        }
        return RenderSettings(
            depth: DepthSettings(subject: subject, yaw: yaw, pitch: pitch, scale: scale),
            texture: textureSource == .image ? texture : nil, textureSize: textureSize,
            repeatFraction: repeatFraction, relief: relief, direction: direction,
            preserveMotifs: textureSource == .image && preserveMotifs
        )
    }

    private var inspectionRequest: InspectionRequest? {
        guard inputMode == .inspect, let inspectionFile else { return nil }
        return InspectionRequest(image: inspectionFile.image,
                                 repeatWidth: automaticPeriod ? nil : Int(inspectionPeriod.rounded()),
                                 direction: inspectionDirection)
    }

    private var depthIsInteractive: Bool {
        canvasMode == .depth && (inputMode == .text || inputMode == .stl)
    }

    private var canDropInspection: Bool {
        !importing && !exporting && !showingFileImporter && cropRequest == nil && creationSheet == nil
    }

    private var dropsDepthImage: Bool {
        inputMode == .draw && canvasMode == .draw
    }

    var body: some View {
        let settings = settings
        let inspectionRequest = inspectionRequest
        let interactiveSettings = depthIsInteractive ? settings?.depth : nil
        HStack(spacing: 0) {
            sidebar
            Divider()
            workspace(settings: settings)
        }
        .background(Color(red: 0.09, green: 0.10, blue: 0.12))
        .task(id: settings) { await refresh(settings, interactive: interactiveSettings != nil) }
        .onChange(of: interactiveSettings, initial: true) { previous, current in
            let subjectChanged = previous?.subject != current?.subject
            if subjectChanged { stopInteractiveDepth() }
            if let current, subjectChanged || previewSettings?.depth != current {
                queueInteractiveDepth(current)
            } else {
                pendingDepth = nil
            }
        }
        .onDisappear { stopInteractiveDepth() }
        .task(id: inspectionRequest) { await refreshInspection(inspectionRequest) }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: importKind.contentTypes) { result in
            importFile(result, kind: importKind)
        }
        .sheet(item: $cropRequest) { request in
            TextureCrop(image: request.image, textureSize: request.textureSize, selection: request.selection) {
                image, selection in
                applyTexture(image, selection: selection, request: request)
            }
        }
        .sheet(item: $creationSheet) { sheet in
            if let settings {
                switch sheet {
                case .quality:
                    QualityCheckSheet(worker: worker, settings: settings, outputWidth: outputSize.width) { relief = $0 }
                case .animation:
                    AnimationSheet(worker: worker, settings: settings)
                }
            }
        }
        .alert("StereoTile", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        ), presenting: message) { _ in
            Button("好", role: .cancel) { message = nil }
        } message: { message in
            Text(message)
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    sectionTitle("输入", icon: "cube")
                    Picker("输入类型", selection: Binding(get: { inputMode }, set: { selectInput($0) })) {
                        ForEach(InputMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    inputControls
                }
                if inputMode != .inspect {
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle("纹理来源", icon: "square.grid.3x3.fill")
                        textureControls
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle("立体效果", icon: "eyes")
                        parameter("重复间距", value: $repeatFraction, range: 0.045...0.15, step: 0.005,
                                  readout: repeatFraction.formatted(.percent.precision(.fractionLength(1))))
                        parameter("立体强度", value: $relief, range: 0...0.45, step: 0.01,
                                  readout: relief.formatted(.percent))
                        directionPicker($direction)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .frame(width: 292)
        .background(.white.opacity(0.03))
    }

    @ViewBuilder
    private var inputControls: some View {
        switch inputMode {
        case .text:
            TextEditor(text: $text)
                .font(.system(size: 19, weight: .semibold))
                .scrollContentBackground(.hidden)
                .frame(height: 54)
                .padding(6)
                .background(.black.opacity(0.22), in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.11)) }
                .accessibilityLabel("立体文字")
            parameter("挤出厚度", value: $extrusion, range: 0.04...0.85, step: 0.01,
                      readout: extrusion.formatted(.percent))
        case .stl:
            if let model {
                Label(model.name, systemImage: "doc")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.name)
            }
            Button {
                chooseFile(.stl)
            } label: {
                Label(model == nil ? "打开 STL…" : "更换 STL…", systemImage: "folder")
            }
            .disabled(importing)
        case .draw:
            HStack {
                Button {
                    chooseFile(.depthImage)
                } label: {
                    Label(drawingBase == nil ? "导入深度图…" : "更换底图…", systemImage: "photo.badge.plus")
                }
                if drawingBase != nil {
                    Menu("底图") {
                        Button("反转前后") { editDrawingBase(.invert) }
                        Button("平滑深度") { editDrawingBase(.smooth) }
                        Button("恢复原底图") {
                            if let original = drawingBase?.original { drawingBase?.image = original }
                        }
                        Divider()
                        Button("移除底图") { drawingBase = nil }
                    }
                    .fixedSize()
                }
            }
            .disabled(importing)
            if let drawingBase {
                Text(drawingBase.filename)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(drawingBase.filename)
            }
            Picker("笔刷工具", selection: $erasing) {
                Label("笔刷", systemImage: "paintbrush").tag(false)
                Label("橡皮擦", systemImage: "eraser").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            parameter("笔刷大小", value: $brushWidth, range: 0.005...0.30, step: 0.005,
                      readout: brushWidth.formatted(.percent.precision(.fractionLength(1))))
            parameter("笔刷深度", value: $brushDepth, range: 0.05...1, step: 0.01,
                      readout: brushDepth.formatted(.percent))
                .disabled(erasing)
            HStack {
                Button {
                    strokes.removeLast()
                } label: {
                    Label("撤销", systemImage: "arrow.uturn.backward")
                }
                Button {
                    strokes.removeAll()
                } label: {
                    Label("清空", systemImage: "trash")
                }
            }
            .disabled(strokes.isEmpty)
        case .inspect:
            inspectionControls
        }

        if inputMode == .text || inputMode == .stl {
            Group {
                parameter("水平旋转", value: $yaw, range: Self.yawRange, step: 1, readout: "\(Int(yaw.rounded()))°")
                parameter("俯仰", value: $pitch, range: Self.pitchRange, step: 1, readout: "\(Int(pitch.rounded()))°")
                parameter("主体大小", value: $scale, range: Self.scaleRange, step: 0.01,
                          readout: scale.formatted(.percent))
            }
            .disabled(inputMode == .stl && model == nil)
        }
    }

    @ViewBuilder
    private var inspectionControls: some View {
        if let inspectionFile {
            Label(inspectionFile.name, systemImage: "photo")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(inspectionFile.name)
        }
        Button {
            chooseFile(.stereogram)
        } label: {
            Label(inspectionFile == nil ? "打开立体图…" : "更换立体图…", systemImage: "folder")
        }
        .disabled(importing)

        if let inspectionFile {
            let limits = StereogramInspector.periodRange(for: inspectionFile.image)
            directionPicker($inspectionDirection)
            Toggle("自动识别重复周期", isOn: Binding(get: { automaticPeriod }, set: { enabled in
                if !enabled, let inspected { inspectionPeriod = Double(inspected.repeatWidth) }
                automaticPeriod = enabled
            }))
                .toggleStyle(.checkbox)
            if automaticPeriod {
                if let inspected, inspected.request == inspectionRequest {
                    LabeledContent("重复周期", value: "\(inspected.repeatWidth) px")
                        .font(.callout)
                        .monospacedDigit()
                }
            } else {
                parameter("重复周期", value: $inspectionPeriod,
                          range: Double(limits.lowerBound)...Double(limits.upperBound), step: 1,
                          readout: "\(Int(inspectionPeriod.rounded())) px")
            }
            Toggle("标出不确定区域", isOn: $showUncertainty)
                .toggleStyle(.checkbox)
                .disabled(inspected?.request != inspectionRequest)
                .help("橙色表示纹理匹配较弱或存在多种可能。")
        }
    }

    @ViewBuilder
    private var textureControls: some View {
        Picker("纹理来源", selection: Binding(get: { textureSource }, set: { source in
            if source == .image && texture == nil {
                chooseFile(.texture)
            } else {
                textureSource = source
            }
        })) {
            Text("内置噪点").tag(TextureSource.noise)
            Text(texture == nil ? "导入图片…" : "图片纹理").tag(TextureSource.image)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(importing)

        if textureSource == .noise {
            Picker("噪点分辨率", selection: $textureSize) {
                ForEach(TextureCrop.sizes, id: \.self) { size in
                    Text("\(size) × \(size)").tag(size)
                }
            }
        } else if let texture, let originalTexture {
            HStack(spacing: 11) {
                Image(decorative: texture, scale: 1, orientation: .up)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 44, height: 44)
                    .background(.white)
                    .clipShape(.rect(cornerRadius: 5))
                    .accessibilityLabel("自选纹理")
                VStack(alignment: .leading, spacing: 4) {
                    Text("图片分辨率").fontWeight(.medium)
                    Text("\(texture.width) × \(texture.height)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button("裁剪…") {
                    cropRequest = CropRequest(image: originalTexture, textureSize: texture.width,
                                              selection: textureSelection)
                }
                .disabled(importing)
            }
            Button {
                chooseFile(.texture)
            } label: {
                Label("更换图片…", systemImage: "photo")
            }
            .disabled(importing)
            if textureSupportsMotifs {
                Toggle("保持图案完整", isOn: $preserveMotifs)
                    .toggleStyle(.checkbox)
                    .help("以完整图案为单位调整间距。立体轮廓的精细程度取决于图案大小。")
            }
        }
    }

    private func applyTexture(_ image: CGImage, selection: TextureCrop.Selection, request: CropRequest) {
        do {
            let supportsMotifs = try MotifStereogram(texture: image) != nil
            preserveMotifs = supportsMotifs && (request.selection == nil || !textureSupportsMotifs || preserveMotifs)
            textureSupportsMotifs = supportsMotifs
            originalTexture = request.image
            texture = image
            textureSelection = selection
            textureSource = .image
        } catch {
            message = error.localizedDescription
        }
    }

    private func workspace(settings: RenderSettings?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("StereoTile")
                    .font(.system(size: 25, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("显示", selection: $canvasMode) {
                    if inputMode == .draw {
                        Text(CanvasMode.draw.rawValue).tag(CanvasMode.draw)
                    }
                    if inputMode == .inspect {
                        Text(CanvasMode.original.rawValue).tag(CanvasMode.original)
                        Text(CanvasMode.compare.rawValue).tag(CanvasMode.compare)
                    } else {
                        Text(CanvasMode.stereo.rawValue).tag(CanvasMode.stereo)
                    }
                    Text(CanvasMode.depth.rawValue).tag(CanvasMode.depth)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                if inputMode != .inspect {
                    Button("观看", systemImage: "eyes") {
                        if let settings, let preview, previewSettings == settings {
                            openViewer(settings: settings, preview: preview)
                        }
                    }
                    .disabled(settings == nil || previewSettings != settings)
                    Menu("作品工具", systemImage: "ellipsis.circle") {
                        Button("导出前检查", systemImage: "checkmark.rectangle") { creationSheet = .quality }
                        Button("旋转动画…", systemImage: "film") { creationSheet = .animation }
                            .disabled(inputMode == .draw)
                    }
                    .help("导出前检查与旋转动画")
                    .fixedSize()
                    .disabled(settings == nil || exporting)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 15)
            Divider()

            canvas(settings: settings)
                .padding(.horizontal, 23)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.22))
                .overlay {
                    if inspectionDropTargeted && canDropInspection {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            .overlay(alignment: .top) {
                                Label(dropsDepthImage ? "放开以导入深度图" : "放开以检阅",
                                      systemImage: "tray.and.arrow.down")
                                    .font(.callout.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(.regularMaterial, in: .capsule)
                                    .padding(12)
                            }
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $inspectionDropTargeted) { providers in
                    receiveInspectionDrop(providers)
                }

            Divider()
            HStack(spacing: 12) {
                if importing || exporting || previewInProgress {
                    ProgressView().controlSize(.small)
                }
                if let status {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if inputMode == .inspect {
                    Button("用这个深度图创作", systemImage: "paintbrush") {
                        guard let inspected, let inspectionFile, inspected.request == inspectionRequest else { return }
                        setDrawingBase(inspected.depth, filename: inspectionFile.name)
                    }
                    .disabled(inspected == nil || inspected?.request != inspectionRequest || exporting)
                    Button {
                        guard let inspected, inspected.request == inspectionRequest else { return }
                        savePNG(named: "StereoTile-Depth.png") { url in
                            try await worker.exportPNG(inspected.depth, to: url)
                        }
                    } label: {
                        Label("导出深度图", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(inspected == nil || inspected?.request != inspectionRequest || exporting)
                } else {
                    if canvasMode == .stereo {
                        Toggle("对焦点", isOn: $showGuides)
                            .toggleStyle(.checkbox)
                        Divider().frame(height: 20)
                    }
                    Picker("导出尺寸", selection: $outputSize) {
                        ForEach(OutputSize.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button {
                        guard let settings else { return }
                        let size = outputSize
                        savePNG(named: "StereoTile.png") { url in
                            try await worker.export(settings, width: size.width, height: size.height, to: url)
                        }
                    } label: {
                        Label("导出 PNG", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(settings == nil || exporting)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
    }

    private func canvas(settings: RenderSettings?) -> some View {
        let hasSource = settings != nil
        return GeometryReader { geometry in
            let ratio: CGFloat = if inputMode == .inspect, let image = inspectionFile?.image {
                CGFloat(image.width) / CGFloat(image.height) * (canvasMode == .compare ? 2 : 1)
            } else {
                1.5
            }
            let guideHeight: CGFloat = inputMode == .inspect ? 0 : 24
            let width = max(0, min(geometry.size.width, (geometry.size.height - guideHeight) * ratio))
            let height = width / ratio
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if canvasMode == .stereo, showGuides, hasSource, let preview {
                        circle
                        Spacer().frame(width: max(0, width * preview.repeatFraction - 6))
                        circle
                    }
                }
                .frame(height: guideHeight)
                .accessibilityHidden(true)
                canvasContent(settings: settings)
                    .frame(width: width, height: height)
                    .background(.black)
                    .overlay {
                        if hasSource && depthIsInteractive {
                            DepthPreviewInteraction(
                                onRotate: { rotateDepthPreview($0, $1) },
                                onZoom: { zoomDepthPreview($0) }
                            )
                            .accessibilityHidden(true)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.white.opacity(0.16))
                            .allowsHitTesting(false)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func canvasContent(settings: RenderSettings?) -> some View {
        if inputMode == .inspect {
            inspectionCanvas
        } else if inputMode == .draw, canvasMode == .draw {
            DrawCanvas(strokes: $strokes, base: drawingBase?.image,
                       brushWidth: brushWidth, brushDepth: erasing ? 0 : brushDepth)
        } else if let settings, let image = canvasPreview(for: settings), previewError == nil {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.low)
                .accessibilityLabel(canvasMode == .depth ? "深度图" : "单图立体图")
        } else if let previewError, settings != nil {
            ContentUnavailableView("无法生成预览", systemImage: "exclamationmark.triangle",
                                   description: Text(previewError))
        } else if settings == nil {
            ContentUnavailableView(inputMode == .stl ? "打开一个 STL 模型" : "输入要挤出的文字",
                                   systemImage: inputMode == .stl ? "cube" : "textformat")
        } else {
            ProgressView().controlSize(.large)
        }
    }

    private func canvasPreview(for settings: RenderSettings) -> CGImage? {
        guard canvasMode == .depth else { return preview?.image }
        if previewSettings?.depth == settings.depth { return preview?.depth }
        if let interactiveDepth, interactiveDepth.subject == settings.depth.subject {
            return interactiveDepth.image
        }
        if previewSettings?.depth.subject == settings.depth.subject { return preview?.depth }
        return nil
    }

    @ViewBuilder
    private var inspectionCanvas: some View {
        if let inspectionFile {
            if canvasMode == .original {
                Image(decorative: inspectionFile.image, scale: 1, orientation: .up)
                    .resizable()
                    .interpolation(.low)
                    .accessibilityLabel("原图")
            } else if let inspectionError {
                ContentUnavailableView("无法估算深度", systemImage: "exclamationmark.triangle",
                                       description: Text(inspectionError))
            } else if let inspected, inspected.request == inspectionRequest {
                if canvasMode == .compare {
                    HStack(spacing: 1) {
                        comparisonLabel("原图") {
                            Image(decorative: inspectionFile.image, scale: 1, orientation: .up)
                                .resizable().interpolation(.low)
                        }
                        comparisonLabel("深度图") {
                            inspectedDepth(inspected.depth, uncertainty: inspected.uncertainty)
                        }
                    }
                } else {
                    inspectedDepth(inspected.depth, uncertainty: inspected.uncertainty)
                }
            } else {
                ProgressView().controlSize(.large)
            }
        } else {
            ContentUnavailableView("拖入一张单图立体图", systemImage: "eyes",
                                   description: Text("也可以从侧栏打开图片。"))
        }
    }

    private func inspectedDepth(_ image: CGImage, uncertainty: CGImage) -> some View {
        Image(decorative: image, scale: 1, orientation: .up)
            .resizable()
            .interpolation(.low)
            .overlay {
                if showUncertainty {
                    Image(decorative: uncertainty, scale: 1, orientation: .up)
                        .resizable()
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("估算的相对深度图")
    }

    private func comparisonLabel(_ name: String, @ViewBuilder image: () -> some View) -> some View {
        image()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                Text(name)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: .capsule)
                    .padding(8)
            }
    }

    private var circle: some View {
        Circle().fill(.white.opacity(0.9)).frame(width: 6, height: 6)
    }

    private var previewInProgress: Bool {
        if inputMode == .inspect { return inspecting }
        return rendering && canvasMode != .draw && (!depthIsInteractive || (preview == nil && interactiveDepth == nil))
    }

    private var status: String? {
        if importing { return "读取文件…" }
        if exporting { return "导出中…" }
        if inputMode == .inspect {
            if inspecting { return "估算深度…" }
            if inspectionError != nil { return "无法估算深度。" }
            if inspected != nil {
                return showUncertainty && canvasMode != .original ? "橙色表示匹配不确定。" : "相对深度，浅色更近。"
            }
            return nil
        }
        if canvasMode == .draw { return "浅色更近，黑色为背景。" }
        if previewInProgress { return "生成预览…" }
        if depthIsInteractive, settings != nil {
            if let interactiveDepthError { return interactiveDepthError }
            return "拖动旋转，滚轮或捏合缩放。"
        }
        guard preview != nil else { return nil }
        if canvasMode == .stereo {
            if direction == .crossed { return "看向画面前方，融合重复纹理。" }
            return showGuides ? "放松视线，直到上方两点看起来有三个。" : "放松视线，像是在看图像后方。"
        }
        return "浅色更近，黑色为背景。"
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 14, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func directionPicker(_ direction: Binding<StereoDirection>) -> some View {
        Picker("观看方式", selection: direction) {
            ForEach(StereoDirection.allCases) { Text($0.rawValue).tag($0) }
        }
    }

    private func parameter(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double, readout: String) -> some View {
        // SwiftUI's stepped slider adds visible ticks on macOS 26 and later.
        let snapped = Binding(get: { value.wrappedValue }, set: { proposed in
            let offset = ((proposed - range.lowerBound) / step).rounded()
            value.wrappedValue = min(range.upperBound, max(range.lowerBound, range.lowerBound + offset * step))
        })
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(readout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            Slider(value: snapped, in: range) { Text(title) }
                .labelsHidden()
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                    let increase = key.key == .rightArrow || key.key == .upArrow
                    snapped.wrappedValue += increase ? step : -step
                    return .handled
                }
                .accessibilityValue(Text(readout))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: snapped.wrappedValue += step
                    case .decrement: snapped.wrappedValue -= step
                    @unknown default: break
                    }
                }
        }
    }

    private func selectInput(_ mode: InputMode) {
        switch mode {
        case .draw: canvasMode = .draw
        case .inspect: canvasMode = .depth
        case .text, .stl:
            if inputMode == .inspect || canvasMode == .draw { canvasMode = .stereo }
        }
        inputMode = mode
    }

    private func rotateDepthPreview(_ horizontal: CGFloat, _ vertical: CGFloat) {
        let sensitivity = 0.45
        yaw = (yaw + Double(horizontal) * sensitivity).remainder(dividingBy: 360)
        let newPitch = pitch + Double(vertical) * sensitivity
        pitch = min(Self.pitchRange.upperBound, max(Self.pitchRange.lowerBound, newPitch))
    }

    private func zoomDepthPreview(_ factor: Double) {
        scale = min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, scale * factor))
    }

    private func queueInteractiveDepth(_ settings: DepthSettings) {
        // Keep only the newest angle waiting while the current frame finishes.
        pendingDepth = settings
        guard interactiveDepthTask == nil else { return }
        interactiveDepthTask = Task {
            defer {
                if !Task.isCancelled { interactiveDepthTask = nil }
            }
            while !Task.isCancelled, let next = pendingDepth {
                pendingDepth = nil
                do {
                    let image = try await worker.interactiveDepthPreview(next)
                    try Task.checkCancellation()
                    interactiveDepth = (next.subject, image)
                    interactiveDepthError = nil
                } catch is CancellationError {
                    return
                } catch DepthError.edgeOnGeometry {
                    // The full-size preview evaluates edge-on poses after the pointer settles.
                } catch {
                    guard !Task.isCancelled else { return }
                    interactiveDepthError = error.localizedDescription
                }
            }
        }
    }

    private func stopInteractiveDepth() {
        interactiveDepthTask?.cancel()
        interactiveDepthTask = nil
        pendingDepth = nil
        interactiveDepth = nil
        interactiveDepthError = nil
    }

    private func refresh(_ settings: RenderSettings?, interactive: Bool) async {
        guard !Task.isCancelled else { return }
        previewError = nil
        guard let settings else {
            preview = nil
            previewSettings = nil
            rendering = false
            return
        }
        rendering = true
        do {
            try await Task.sleep(for: .milliseconds(interactive ? 140 : 75))
            let result = try await worker.preview(settings)
            try Task.checkCancellation()
            preview = result
            previewSettings = settings
            previewError = nil
            rendering = false
        } catch is CancellationError {
            // A newer set of controls owns the preview status.
        } catch {
            guard !Task.isCancelled else { return }
            preview = nil
            previewSettings = nil
            previewError = error.localizedDescription
            rendering = false
        }
    }

    private func chooseFile(_ kind: ImportKind) {
        importKind = kind
        showingFileImporter = true
    }

    private func setDrawingBase(_ image: CGImage, filename: String) {
        drawingBase = (filename, image, image)
        selectInput(.draw)
    }

    private func editDrawingBase(_ edit: DepthImageEdit) {
        guard let image = drawingBase?.image else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                drawingBase?.image = try await worker.editDepthImage(image, edit: edit)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func openViewer(settings: RenderSettings, preview: RenderedPreview) {
        if let viewingWindow, viewingWindow.isVisible {
            viewingWindow.makeKeyAndOrderFront(nil)
            return
        }
        let content = ViewingRoom(worker: worker, settings: settings, preview: preview)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "StereoTile · 观看"
        window.styleMask.insert(.resizable)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.setContentSize(NSSize(width: 1080, height: 720))
        window.isReleasedWhenClosed = false
        window.center()
        viewingWindow = window
        window.makeKeyAndOrderFront(nil)
        window.toggleFullScreen(nil)
    }

    private func refreshInspection(_ request: InspectionRequest?) async {
        guard !Task.isCancelled else { return }
        guard let request, inspected?.request != request else {
            inspecting = false
            return
        }
        inspecting = true
        inspectionError = nil
        do {
            try await Task.sleep(for: .milliseconds(75))
            let result = try await worker.inspect(request.image, repeatWidth: request.repeatWidth,
                                                  direction: request.direction)
            try Task.checkCancellation()
            inspected = (request, result.depth, result.repeatWidth, result.uncertainty)
            inspecting = false
        } catch is CancellationError {
            // A newer request owns the inspection status.
        } catch {
            guard !Task.isCancelled else { return }
            inspected = nil
            inspectionError = error.localizedDescription
            inspecting = false
        }
    }

    private func importFile(_ result: Result<URL, Error>, kind: ImportKind) {
        importing = true
        Task {
            await finishImport(result, kind: kind)
        }
    }

    private func receiveInspectionDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canDropInspection, providers.count == 1 else { return false }
        let kind: ImportKind = dropsDepthImage ? .depthImage : .stereogram
        importing = true
        providers[0].loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
            let result = Result {
                if let error { throw error }
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                    throw CocoaError(.fileReadUnsupportedScheme, userInfo: [
                        NSLocalizedDescriptionKey: "请拖入一张本地图片文件。"
                    ])
                }
                return url
            }
            Task { @MainActor in
                await finishImport(result, kind: kind)
            }
        }
        return true
    }

    private func finishImport(_ result: Result<URL, Error>, kind: ImportKind) async {
        defer { importing = false }
        do {
            let url = try result.get()
            switch kind {
            case .stl:
                let data = try await worker.importSTL(from: url)
                model = (url.lastPathComponent, data)
            case .texture:
                let image = try await worker.importImage(from: url)
                cropRequest = CropRequest(image: image, textureSize: 256, selection: nil)
            case .depthImage:
                let image = try await worker.importImage(from: url)
                let gray = try await worker.editDepthImage(image, edit: .importGrayscale)
                setDrawingBase(gray, filename: url.lastPathComponent)
            case .stereogram:
                let image = try await worker.importImage(from: url)
                let limits = StereogramInspector.periodRange(for: image)
                automaticPeriod = true
                inspectionPeriod = Double(min(limits.upperBound, max(limits.lowerBound, image.width / 10)))
                inspected = nil
                inspectionError = nil
                inspectionFile = (url.lastPathComponent, image)
                selectInput(.inspect)
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func savePNG(named name: String, write: @escaping (URL) async throws -> Void) {
        Task {
            exporting = true
            defer { exporting = false }
            do {
                guard let url = try await chooseSaveURL(named: name, contentType: .png) else { return }
                try await write(url)
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
