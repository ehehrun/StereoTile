import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
func chooseSaveURL(named name: String, contentType: UTType) async throws -> URL? {
    guard let window = NSApp.keyWindow else { throw WorkspaceError.saveLocation }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [contentType]
    panel.nameFieldStringValue = name
    panel.canCreateDirectories = true
    let response = await panel.beginSheetModal(for: window)
    if response == .cancel { return nil }
    guard response == .OK, let url = panel.url else { throw WorkspaceError.saveLocation }
    return url
}

struct ViewingRoom: View {
    let worker: RenderWorker
    let originalSettings: RenderSettings
    let original: RenderedPreview

    @State private var viewingPractice = true
    @State private var learned = false
    @State private var roomSize = 0.88
    @State private var practiceRelief = 0.22
    @State private var settings: RenderSettings
    @State private var image: CGImage?
    @State private var issue: String?

    init(worker: RenderWorker, settings: RenderSettings, preview: RenderedPreview) {
        self.worker = worker
        originalSettings = settings
        original = preview
        _settings = State(initialValue: settings)
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Picker("观看内容", selection: $viewingPractice) {
                    Text("练习图").tag(true)
                    Text("我的作品").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                Picker("观看方式", selection: $settings.direction) {
                    ForEach(StereoDirection.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Button("切换全屏", systemImage: "arrow.up.left.and.arrow.down.right") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                .labelStyle(.iconOnly)
                Button("返回编辑") { NSApp.keyWindow?.performClose(nil) }
            }
            GeometryReader { geometry in
                let width = max(0, min(geometry.size.width, (geometry.size.height - 24) * 1.5) * roomSize)
                VStack(spacing: 0) {
                    HStack(spacing: max(0, width * original.repeatFraction - 7)) {
                        Circle().fill(.white).frame(width: 7, height: 7)
                        Circle().fill(.white).frame(width: 7, height: 7)
                    }
                    .frame(height: 24)
                    .accessibilityHidden(true)
                    ZStack {
                        Color.black
                        if let issue {
                            ContentUnavailableView("无法生成观看图", systemImage: "exclamationmark.triangle",
                                                   description: Text(issue))
                        } else if let image {
                            Image(decorative: image, scale: 1, orientation: .up)
                                .resizable()
                                .interpolation(.low)
                                .accessibilityLabel(viewingPractice ? "立体练习图" : "作品")
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(width: width, height: width / 1.5)
                    .clipShape(.rect(cornerRadius: 6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(settings.direction == .parallel ? "放松视线，像看向画面后方，直到两点看成三点。"
                                                         : "看向屏幕前方，让两个对焦点在中间合成第三点。")
                    if viewingPractice {
                        Text("练习图里藏着一个圆形浮雕。")
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Slider(value: $roomSize, in: 0.45...1) { Text("画面大小") }
                    .frame(width: 150)
                Slider(value: viewingPractice ? $practiceRelief : $settings.relief,
                       in: 0...0.45) { Text("立体强度") }
                    .frame(width: 150)
                if viewingPractice {
                    Button(learned ? "回到作品" : "我看到了") {
                        learned = true
                        viewingPractice = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .font(.callout)
        }
        .padding(22)
        .frame(minWidth: 830, minHeight: 580)
        .background(Color(red: 0.08, green: 0.09, blue: 0.11))
        .preferredColorScheme(.dark)
        .tint(Color(red: 1, green: 0.67, blue: 0.42))
        .task(id: Request(settings: settings, practice: viewingPractice, practiceRelief: practiceRelief)) { await load() }
    }

    private struct Request: Equatable {
        let settings: RenderSettings
        let practice: Bool
        let practiceRelief: Double
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        let settings = settings
        let practice = viewingPractice
        let practiceRelief = practiceRelief
        if !practice, settings == originalSettings {
            image = original.image
            issue = nil
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(65))
            let result: CGImage
            if practice {
                result = try await worker.practice(for: settings, relief: practiceRelief)
            } else {
                result = try await worker.preview(settings).image
            }
            try Task.checkCancellation()
            image = result
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
        }
    }
}

struct QualityCheckSheet: View {
    let worker: RenderWorker
    let settings: RenderSettings
    let outputWidth: Int
    let onApply: (Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var report: QualityCheck?
    @State private var issue: String?
    @State private var showAbruptEdges = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("导出前检查").font(.title2.weight(.semibold))
            if let report {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("纹理平铺").fontWeight(.semibold)
                        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                            ForEach(0..<3) { _ in
                                GridRow {
                                    ForEach(0..<3) { _ in
                                        Image(decorative: report.texture, scale: 1, orientation: .up)
                                            .resizable().interpolation(.none)
                                            .frame(width: 48, height: 48)
                                    }
                                }
                            }
                        }
                        .background(.white)
                        .clipShape(.rect(cornerRadius: 5))
                        .accessibilityLabel("纹理三乘三平铺")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Label(report.seamRatio > 1.85 ? "纹理边缘的差异较大，平铺后可能出现接缝。" : "未检测到明显的平铺接缝。",
                              systemImage: report.seamRatio > 1.85 ? "exclamationmark.triangle" : "checkmark.circle")
                        if report.textureDetail < 10 {
                            Label("纹理变化较少，可以换成细节更丰富的图片。", systemImage: "exclamationmark.triangle")
                        }
                        Text("当前导出尺寸的最大视差变化约为 \(report.shift) px。")
                        if report.sharpRows > 5 {
                            Text("约 \(report.sharpRows)% 的扫描行存在较陡的深度变化。对比较低强度，看看轮廓是否更容易隐藏。")
                        }
                        if report.sharpRows > 0 {
                            Toggle("标出当前图的深度突变", isOn: $showAbruptEdges)
                                .toggleStyle(.checkbox)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 12) {
                    specimen("当前强度 \(settings.relief.formatted(.percent))", image: report.current,
                             overlay: showAbruptEdges ? report.abruptEdges : nil)
                    specimen("较低强度 \(report.suggestedRelief.formatted(.percent))", image: report.softer)
                }
            } else if let issue {
                ContentUnavailableView("无法检查作品", systemImage: "exclamationmark.triangle", description: Text(issue))
                    .frame(height: 380)
            } else {
                ProgressView().frame(maxWidth: .infinity).frame(height: 380)
            }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let report, report.suggestedRelief < settings.relief {
                    Button("应用较低强度") {
                        onApply(report.suggestedRelief)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: 740)
        .task {
            do {
                let result = try await worker.checkQuality(settings, outputWidth: outputWidth)
                try Task.checkCancellation()
                report = result
            } catch is CancellationError {
                return
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private func specimen(_ title: String, image: CGImage, overlay: CGImage? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout.weight(.medium))
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable().interpolation(.low)
                .aspectRatio(1.5, contentMode: .fit)
                .overlay {
                    if let overlay {
                        Image(decorative: overlay, scale: 1, orientation: .up)
                            .resizable()
                            .accessibilityHidden(true)
                    }
                }
                .clipShape(.rect(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity)
    }
}

struct AnimationSheet: View {
    let worker: RenderWorker
    let settings: RenderSettings

    @Environment(\.dismiss) private var dismiss
    @State private var motion: Turntable
    @State private var result: (motion: Turntable, frames: [CGImage])?
    @State private var playing = true
    @State private var started = Date.now
    @State private var elapsedBeforePause = TimeInterval.zero
    @State private var issue: String?
    @State private var exportIssue: String?
    @State private var exportTask: Task<Void, Never>?
    @State private var progress: Double?

    init(worker: RenderWorker, settings: RenderSettings) {
        self.worker = worker
        self.settings = settings
        let start = settings.depth.yaw
        _motion = State(initialValue: Turntable(start: start, end: start + 60))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("旋转动画").font(.title2.weight(.semibold))
                Spacer()
                Text("GIF · 720 × 480 · 12 fps")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 18) {
                preview
                    .frame(width: 432, height: 288)
                    .background(.black, in: .rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 14) {
                    angle("起始角度", value: $motion.start, range: -180...180)
                    angle("结束角度", value: $motion.end, range: -180...540)
                    Picker("循环时长", selection: $motion.seconds) {
                        ForEach([2, 3, 4, 6, 8, 10, 12], id: \.self) { Text("\($0) 秒").tag($0) }
                    }
                    Button("转一整圈") { motion.end = motion.start + 360 }
                    Text(motion.fullTurn ? "连续整圈旋转" : "到达结束角度后转回起点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("播放预览", isOn: $playing)
                        .toggleStyle(.checkbox)
                }
                .frame(width: 206, alignment: .leading)
                .disabled(exportTask != nil)
            }
            HStack {
                if let progress {
                    ProgressView(value: progress)
                        .accessibilityLabel("GIF 导出进度")
                    Button("取消导出") { exportTask?.cancel() }
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(exportTask != nil)
                Button("导出 GIF…") { exportGIF() }
                    .buttonStyle(.borderedProminent)
                    .disabled(exportTask != nil || result?.motion != motion)
            }
        }
        .padding(22)
        .interactiveDismissDisabled(exportTask != nil)
        .task(id: motion) { await load(motion) }
        .onChange(of: playing) { _, playing in
            if playing {
                started = .now
            } else {
                elapsedBeforePause += max(0, Date.now.timeIntervalSince(started))
            }
        }
        .alert("无法导出 GIF", isPresented: Binding(get: { exportIssue != nil },
                                                     set: { if !$0 { exportIssue = nil } }),
               presenting: exportIssue) { _ in
            Button("好", role: .cancel) {}
        } message: { Text($0) }
    }

    @ViewBuilder
    private var preview: some View {
        if let issue {
            ContentUnavailableView("无法生成动画", systemImage: "exclamationmark.triangle", description: Text(issue))
        } else if let result, result.motion == motion {
            TimelineView(.animation(minimumInterval: 1 / Double(Turntable.frameRate), paused: !playing)) { clock in
                let elapsed = elapsedBeforePause + (playing ? max(0, clock.date.timeIntervalSince(started)) : 0)
                let frame = Int(elapsed * Double(Turntable.frameRate)) % result.frames.count
                Image(decorative: result.frames[frame], scale: 1, orientation: .up)
                    .resizable()
                    .interpolation(.low)
                    .clipShape(.rect(cornerRadius: 6))
                    .accessibilityLabel("旋转动画预览")
            }
        } else {
            ProgressView()
        }
    }

    private func angle(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title, value: "\(Int(value.wrappedValue.rounded()))°")
                .monospacedDigit()
            Slider(value: value, in: range) { Text(title) }
                .labelsHidden()
        }
    }

    private func load(_ motion: Turntable) async {
        guard !Task.isCancelled else { return }
        issue = nil
        do {
            try await Task.sleep(for: .milliseconds(125))
            let frames = try await worker.animationPreview(settings, motion: motion)
            try Task.checkCancellation()
            started = .now
            elapsedBeforePause = 0
            result = (motion, frames)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
        }
    }

    private func exportGIF() {
        let motion = motion
        exportTask = Task {
            defer {
                progress = nil
                exportTask = nil
            }
            do {
                guard let url = try await chooseSaveURL(named: "StereoTile-Animation.gif", contentType: .gif) else { return }
                progress = 0
                try await worker.exportAnimation(settings, motion: motion, to: url) { value in
                    await MainActor.run { progress = value }
                }
            } catch is CancellationError {
                return
            } catch {
                exportIssue = error.localizedDescription
            }
        }
    }
}
