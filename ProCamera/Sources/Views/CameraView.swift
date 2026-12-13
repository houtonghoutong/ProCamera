import SwiftUI
import AVFoundation
import UIKit
import CoreMedia
import Photos

@MainActor
struct CameraView: View {

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraManager()
    private let tracker = VisionTracker()

    // Silhouette
    @State private var silhouette: SilhouetteState?
    /// 记录缩放手势的活跃时间，拖拽热区在捏合期间让位。
    @State private var pinchActivity = PinchActivity()
    /// 缩放剪影时上一次捏合回调的倍率，用来换算这一帧的增量。
    @State private var silhouettePinchScale: CGFloat = 1
    @State private var isAnalyzing   = false
    @State private var analysisError: String?
    @State private var personBox: CGRect?
    /// 近景兜底检测到的人脸框（只有人形检测没有结果时才有）。
    @State private var faceBox: CGRect?
    @State private var isMatch       = false
    @State private var lastAlignmentHaptic: TimeInterval = -.infinity

    @State private var recommendedLens: CameraLens?
    @State private var lensSelectionRevision = 0
    /// 手动双指变焦进行中：焦段栏上方实时显示精确倍率。
    @State private var isPinchingZoom = false

    // 人像 / 风景 / 美食三模式
    @State private var shootingMode: ShootingMode = .portrait
    @State private var analysisGeneration = 0
    @State private var landscapeGrid: CompositionGrid?
    @State private var landscapeTip: String?
    @State private var autoSwitch: AutoLensSwitch?
    @State private var autoSwitchGeneration = 0

    // AI tip card (light_tip + reason), auto-fades after a few seconds
    @State private var aiTipText: String?
    @State private var aiTipGeneration = 0

    // UI state
    @State private var showSettings        = false
    @State private var diagExpanded        = false
    @State private var captureError: String?
    /// 正在占用传感器的那一次拍摄；写入相册不算在内。
    @State private var activeCapture: UUID?
    private var isCapturingPhoto: Bool { activeCapture != nil }
    @State private var shutterSequence = 0
    @State private var capturedPhotos: [CapturedPhoto] = []
    /// 本次还没拍照时，左下角显示相册里最新一张的缩略图。
    @State private var libraryThumbnail: CGImage?
    @State private var showGallery = false

    // Focus overlay
    @State private var focusPoint: CGPoint?
    @State private var focusDismissal: Task<Void, Never>?
    @State private var exposureBias: Float = 0
    @State private var exposureDragStart: Float?

    // Haptic
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private let lensSwitchHaptic = UIImpactFeedbackGenerator(style: .soft)
    @State private var shutterHaptic = UIImpactFeedbackGenerator(style: .medium)

    /// 3:4 取景区的尺寸，用来把视频帧坐标换算到屏幕上。
    @State private var viewportSize: CGSize = .zero

    @AppStorage("isLevelEnabled") private var isLevelEnabled = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                // 取景框和照片同为 3:4：屏幕上看到的就是最终拍到的，不再被全屏铺满裁掉两侧。
                let width = geo.size.width
                let height = min(width / Self.photoAspect, geo.size.height)
                viewfinder
                    .frame(width: height * Self.photoAspect, height: height)
                    .clipped()
                    .position(x: width / 2,
                              y: min(Self.viewfinderTopInset, geo.size.height - height) + height / 2)
            }
            ViewfinderLevel(isEnabled: isLevelEnabled, isInForeground: scenePhase == .active && !showGallery)
                .zIndex(1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            directionOverlay
            shutterCurtain.zIndex(2)
            topControls.zIndex(3)
            VStack {
                Spacer()
                bottomControls
            }
            .zIndex(3)
        }
        .task {
            // 先接好逐帧回调，再启动会话。
            wireVisionTracker()
            await camera.setup()
            libraryThumbnail = await Self.latestLibraryThumbnail()
        }
        .onChange(of: shootingMode) { _, _ in resetGuidesForModeChange() }
        .onChange(of: trackerConfiguration) { _, _ in configureTracker() }
        .onChange(of: showGallery) { _, showing in
            // 回看页全屏盖住取景器：暂停相机，回来再继续。
            if showing { camera.pause() } else {
                camera.resume()
                // 回看页里可能删了照片或存了成片，左下角跟着更新。
                Task { libraryThumbnail = await Self.latestLibraryThumbnail() }
            }
        }
        .onAppear {
            configureTracker()
            shutterHaptic.prepare()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera, isLevelEnabled: $isLevelEnabled)
        }
        .fullScreenCover(isPresented: $showGallery) {
            PhotoGalleryView(capturedPhotos: $capturedPhotos)
        }
    }

    /// 照片的宽高比（竖拿 3:4）。
    private static let photoAspect: CGFloat = 3.0 / 4.0
    /// 取景框顶部距安全区的距离，留出顶部按钮。
    private static let viewfinderTopInset: CGFloat = 52

    /// 3:4 取景区：预览、对焦框、剪影和构图线共用同一个坐标系，与照片画幅一一对应。
    private var viewfinder: some View {
        ZStack {
            CameraPreviewView(session: camera.session,
                              canAdjustExposure: focusPoint != nil,
                              onTapFocus: showFocusAt,
                              onExposureDrag: adjustExposure,
                              onPinch: handleZoomPinch)
            focusOverlay
            if shootingMode == .portrait {
                SilhouetteOverlayView(state: $silhouette, matchGreen: isMatch,
                                      pinchActivity: pinchActivity, onPinch: handleZoomPinch)
            } else if let grid = landscapeGrid {
                CompositionGridOverlay(grid: grid)
                    .transition(.opacity)
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { viewportSize = geo.size }
                    .onChange(of: geo.size) { _, size in viewportSize = size }
            }
        }
    }

    @ViewBuilder
    private var focusOverlay: some View {
        if let focusPoint {
            GeometryReader { geo in
                let x = min(geo.size.width - 34, max(34, focusPoint.x * geo.size.width))
                let y = min(geo.size.height - 54, max(54, focusPoint.y * geo.size.height))
                FocusExposureIndicator(bias: exposureBias,
                                       sunOffset: x + 58 <= geo.size.width ? 46 : -46)
                    .position(x: x, y: y)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var directionOverlay: some View {
        if let hint = directionHintText() {
            VStack {
                Spacer()
                Text(hint)
                    .font(.title2.bold())
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(10)
                    .padding(.bottom, 160)
            }
            .allowsHitTesting(false)
        }
    }

    private var shutterCurtain: some View {
        Color.black
            .keyframeAnimator(initialValue: 0.0, trigger: shutterSequence) { curtain, opacity in
                curtain.opacity(opacity)
            } keyframes: { _ in
                MoveKeyframe(0.85)
                LinearKeyframe(0.0, duration: 0.12)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var topControls: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                DiagnosticsPanel(info: camera.diagnostics, isExpanded: $diagExpanded)
                Spacer()
                Button(action: { isLevelEnabled.toggle() }) {
                    Image(systemName: "level")
                        .font(.title2)
                        .foregroundStyle(isLevelEnabled ? .yellow : .white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel("水平仪")
                .accessibilityValue(isLevelEnabled ? "已开启" : "已关闭")
                Button(action: { showSettings = true }) {
                    Image(systemName: "gearshape.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                        .padding(8)
                        .background(Color.black.opacity(0.5))
                        .clipShape(Circle())
                }
                .accessibilityLabel("设置")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            if let captureError {
                HStack(spacing: 8) {
                    Label(captureError, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: { self.captureError = nil }) {
                        Image(systemName: "xmark.circle.fill")
                            .frame(width: 36, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭拍照错误")
                }
                .foregroundStyle(.white)
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .background(.red, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
            }
            if let sessionError = camera.diagnostics.sessionError {
                Text(sessionError)
                    .font(.caption2)
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                    .allowsHitTesting(false)
            }
            if let info = autoSwitch {
                autoSwitchToast(info)
            }
            if shootingMode != .portrait, landscapeTip != nil || landscapeGrid != nil {
                landscapeGuideCard
                    .transition(.opacity)
            }
            if let lens = recommendedLens, lens.id != camera.currentLens?.id {
                Button(action: { selectLens(lens) }) {
                    Label("建议切至 \(lens.label)", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.7), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            if let error = analysisError {
                reasonBubble(error, color: .red.opacity(0.9))
            } else if let tip = aiTipText {
                reasonBubble(tip, color: .white.opacity(0.85))
                    .transition(.opacity)
            }
            Spacer()
        }
        .allowsHitTesting(true)
    }

    // MARK: - Focus ring trigger
    private func showFocusAt(viewPoint: CGPoint, devicePoint: CGPoint) {
        exposureDragStart = nil
        exposureBias = 0
        withAnimation(.easeIn(duration: 0.15)) { focusPoint = viewPoint }
        camera.focusAndExpose(at: devicePoint)
        scheduleFocusDismissal()
    }

    private func scheduleFocusDismissal() {
        focusDismissal?.cancel()
        focusDismissal = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { focusPoint = nil }
        }
    }

    private func adjustExposure(_ drag: CameraPreviewView.ExposureDrag) {
        switch drag {
        case .began:
            guard focusPoint != nil else { return }
            focusDismissal?.cancel()
            exposureDragStart = exposureBias
        case .changed(let verticalDistance):
            guard let start = exposureDragStart else { return }
            let bias = min(2, max(-2, start - Float(verticalDistance / 55)))
            guard bias != exposureBias else { return }
            exposureBias = bias
            camera.setExposureBias(bias)
        case .ended:
            guard exposureDragStart != nil else { return }
            exposureDragStart = nil
            scheduleFocusDismissal()
        }
    }

    // MARK: - Bottom controls
    @ViewBuilder
    private var bottomControls: some View {
        VStack(spacing: 12) {
            if shootingMode == .portrait, silhouette != nil { silhouetteBar }

            ShootingModeSwitch(mode: $shootingMode)

            HStack(spacing: 0) {
                galleryButton
                Spacer()
                shutterButton
                Spacer()
                analysisControls
            }
            .padding(.horizontal, 20)

            zoomReadout
            lensSelector
        }
        .padding(.bottom, 32)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.7)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
    }

    private var galleryButton: some View {
        Button(action: { showGallery = true }) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.14))
                if let image = capturedPhotos.last?.thumbnail ?? libraryThumbnail {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                        .transition(.opacity)
                } else {
                    Image(systemName: "photo").foregroundStyle(.white)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.5)))
            .id(capturedPhotos.last?.id)
            .transition(.opacity)
            .frame(width: 72)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("照片回看")
    }

    private var shutterButton: some View {
        // Analysis does not block the shutter; one photo can be captured at a time.
        Button(action: capturePhoto) {
            Circle()
                .fill(Color.white)
                .frame(width: 72, height: 72)
                .overlay(
                    Circle().stroke(Color.white.opacity(0.5), lineWidth: 4)
                        .frame(width: 84, height: 84)
                )
                .overlay {
                    if isCapturingPhoto { ProgressView().tint(.black.opacity(0.7)) }
                }
        }
        .buttonStyle(ShutterButtonStyle(prepareHaptic: { shutterHaptic.prepare() }))
        .keyframeAnimator(initialValue: 1.0, trigger: shutterSequence) { button, scale in
            button.scaleEffect(scale)
        } keyframes: { _ in
            MoveKeyframe(0.86)
            SpringKeyframe(1.0, duration: 0.24, spring: .snappy)
        }
        .disabled(isCapturingPhoto)
        .opacity(isCapturingPhoto ? 0.55 : 1)
        .accessibilityLabel("拍照")
    }

    private var analysisControls: some View {
        VStack(spacing: 6) {
            Button(action: shootingMode == .portrait ? findPosition : findSceneGuide) {
                VStack(spacing: 2) {
                    Image(systemName: guideIcon).font(.system(size: 22))
                    Text(guideTitle)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(isAnalyzing ? .gray : .white)
                .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(isAnalyzing)
            let isRaw = camera.useProRAW && camera.supportsProRAW
            Text(isRaw ? "RAW" : "HEIF")
                .font(.caption2.bold())
                .foregroundColor(isRaw ? .yellow : .white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.black.opacity(0.5))
                .cornerRadius(4)
        }
        .frame(width: 72)
    }

    private var guideIcon: String {
        switch shootingMode {
        case .portrait: return "person.crop.rectangle"
        case .landscape: return "mountain.2"
        case .food: return "fork.knife"
        }
    }

    private var guideTitle: String {
        switch shootingMode {
        case .portrait: return "找位置"
        case .landscape: return "AI 风景取景"
        case .food: return "AI 美食取景"
        }
    }

    /// 手动捏合变焦时在焦段栏上方实时显示精确倍率；停在某个焦段上时收起，把位置让给高亮的焦段按钮。
    /// 位置固定占位，出现和消失都不会让快门和焦段栏上下跳。
    private var zoomReadout: some View {
        ZStack {
            if (isPinchingZoom || camera.currentLens == nil), !camera.availableLenses.isEmpty {
                let text = CameraManager.zoomLabel(for: camera.zoomFactor)
                Text(text)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.yellow, in: Capsule())
                    .accessibilityLabel("当前倍率 \(text)")
                    .transition(.opacity)
            }
        }
        .frame(height: 24)
        .animation(.easeInOut(duration: 0.15), value: camera.currentLens?.id)
        .animation(.easeInOut(duration: 0.15), value: isPinchingZoom)
    }

    @ViewBuilder
    private var lensSelector: some View {
        HStack(spacing: 8) {
            ForEach(camera.availableLenses) { lens in
                Button(action: { selectLens(lens) }) {
                    Text(lens.label)
                        .font(.caption.bold())
                        .foregroundColor(camera.currentLens?.id == lens.id ? .black : .white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(
                            Capsule().fill(camera.currentLens?.id == lens.id
                                           ? Color.yellow : Color.black.opacity(0.5))
                        )
                }
            }
        }
    }

    /// 剪影未锁定时的毛玻璃浮条：姿态切换 / 锁定 / 复位 / 清除。
    /// 锁定后浮条收起，只留一枚小小的解锁胶囊，画面保持干净。
    @ViewBuilder
    private var silhouetteBar: some View {
        if let silhouette {
            if silhouette.isLocked {
                Button(action: unlockSilhouette) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("解锁剪影")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                HStack(spacing: 2) {
                    ForEach(PoseType.allCases, id: \.self) { pose in
                        let selected = silhouette.pose == pose
                        Button(action: { changePose(pose) }) {
                            Text(pose.shortLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selected ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(selected ? Color.white : .clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(pose.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    barDivider
                    barButton("lock.open", label: "锁定剪影", action: lockSilhouette)
                    barButton("arrow.counterclockwise", label: "复位剪影", action: resetSilhouette)
                    barButton("xmark", label: "清除剪影", action: clearSilhouette)
                }
                .padding(4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var barDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.18))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
    }

    private func barButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Reason bubble
    @ViewBuilder
    private func reasonBubble(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.subheadline).foregroundColor(.black)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(color)
            .cornerRadius(20)
            .shadow(radius: 4)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
    }

    // MARK: - Direction hint
    private func directionHintText() -> String? {
        guard silhouette?.isLocked == true, let target = silhouette?.rect, !isMatch else { return nil }
        if let person = personBox {
            return directionHint(person: person, target: target)?.text
        }
        // 近景只有人脸时没有身形可比，改为提示把脸移进剪影的头部区域。
        if let face = faceBox {
            return SilhouetteAlignment.faceHint(face: face, target: target,
                                                pose: silhouette?.pose ?? .fullBody)?.text
        }
        return nil
    }

    // MARK: - Wire video tracker
    /// 只有人像模式下剪影已锁定、取景器在前台时才需要逐帧判断对齐。
    private struct TrackerConfiguration: Equatable {
        var isEnabled: Bool
        var pose: PoseType
        var viewAspect: CGFloat
    }

    private var trackerConfiguration: TrackerConfiguration {
        TrackerConfiguration(
            isEnabled: shootingMode == .portrait && silhouette?.isLocked == true && !showGallery,
            pose: silhouette?.pose ?? .fullBody,
            viewAspect: viewAspect)
    }

    private var viewAspect: CGFloat {
        viewportSize.height > 0 ? viewportSize.width / viewportSize.height : Self.photoAspect
    }

    private func configureTracker() {
        let configuration = trackerConfiguration
        tracker.configure(isEnabled: configuration.isEnabled, pose: configuration.pose,
                          viewAspect: configuration.viewAspect)
        if !configuration.isEnabled {
            personBox = nil
            faceBox = nil
            if isMatch { withAnimation(.easeInOut(duration: 0.2)) { isMatch = false } }
        }
    }

    private func wireVisionTracker() {
        camera.videoSampleHandler = { [weak tracker] buffer in
            tracker?.processBuffer(buffer)
        }
        tracker.onDetection = { [self] detection in
            guard shootingMode == .portrait, let target = silhouette, target.isLocked else { return }
            let best = detection.persons.max { first, second in
                let a = iou(first, target.rect)
                let b = iou(second, target.rect)
                return a == b ? first.width * first.height < second.width * second.height : a < b
            }
            personBox = best
            // 近景只拍到头肩时人形检测给不出框，改用人脸判断是否落在剪影的头部 / 上半身区域。
            let face = best == nil ? detection.faces.max { $0.width * $0.height < $1.width * $1.height } : nil
            faceBox = face
            let newMatch: Bool
            if let person = best {
                newMatch = SilhouetteAlignment.matches(overlap: iou(person, target.rect), wasMatching: isMatch)
            } else if let face {
                newMatch = SilhouetteAlignment.faceMatches(face: face, target: target.rect,
                                                          pose: target.pose, wasMatching: isMatch)
            } else {
                newMatch = false
            }
            let now = ProcessInfo.processInfo.systemUptime
            if newMatch && !isMatch && now - lastAlignmentHaptic >= SilhouetteAlignment.hapticCooldown {
                lastAlignmentHaptic = now
                haptic.impactOccurred()
            }
            if newMatch != isMatch {
                withAnimation(.easeInOut(duration: 0.35)) { isMatch = newMatch }
            }
        }
    }

    // MARK: - Find position
    private func findPosition() {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        analysisError = nil
        recommendedLens = nil
        dismissAITip()
        let selectionRevision = lensSelectionRevision
        let generation = analysisGeneration

        // Build a downsampled thumbnail from the latest AVCaptureVideoDataOutput frame
        // (lastSampleBuffer) and send it to the API for composition analysis.
        // This path never touches the preview layer and is completely separate from
        // the AVCapturePhotoOutput pipeline — it has nothing to do with the final photo.
        // 本机实际提供的预设焦段：提示词和返回值校验都只用这一份列表。
        let available = camera.availableLenses.map(\.id)
        let currentID = camera.nearestLens?.id ?? "未知"
        Task {
            defer {
                isAnalyzing = false
                isMatch = false
                personBox = nil
            }
            do {
                let image = try await viewfinderSnapshot()
                let result = try await PlacementAPIClient.shared.requestPlacement(
                    image: image, currentLens: currentID, availableLenses: available)
                // 请求期间切换了拍摄模式，结果作废。
                guard generation == analysisGeneration else { return }
                guard result.box.count == 4 else {
                    throw PlacementAPIError.jsonParseError("box 数组长度 \(result.box.count) != 4")
                }

                // Coordinate normalisation compatibility:
                // OpenAI/Gemini return 0–1 floats; Qwen (Alibaba Bailian) may return
                // 0–1000 integers. Detect by checking whether any value exceeds 1.0
                // and divide the whole array by 1000 if so.
                var box = result.box
                if box.contains(where: { $0 > 1.0 }) {
                    box = box.map { $0 / 1000.0 }
                }

                silhouette = SilhouetteState(
                    rect: CGRect(x: box[0], y: box[1], width: box[2], height: box[3]),
                    pose: result.pose, isLocked: false)

                // A manual selection made while the request was in flight takes precedence.
                // 人像只给焦段建议、不自动切镜；返回值同样只认本机列表里的预设 ID。
                if selectionRevision == lensSelectionRevision,
                   let id = LensCandidates.validate(result.recommendedLens,
                                                    candidates: LensCandidates.forPortrait(available: available)),
                   id != camera.currentLens?.id {
                    recommendedLens = camera.availableLenses.first { $0.id == id }
                }

                // Combined AI tip card (light_tip + reason), auto-fades after a few seconds
                showAITip(lightTip: result.lightTip, reason: result.reason)
            } catch {
                guard generation == analysisGeneration else { return }
                analysisError = error.localizedDescription
                silhouette = SilhouetteState(
                    rect: CGRect(x: 0.25, y: 0.10, width: 0.50, height: 0.80),
                    pose: .fullBody, isLocked: false)
            }
        }
    }

    private func selectLens(_ lens: CameraLens) {
        lensSelectionRevision += 1
        recommendedLens = nil
        dismissAutoSwitch()
        focusDismissal?.cancel()
        focusPoint = nil
        exposureDragStart = nil
        // 一键回弹到物理 / 光学品质焦段，不经过中间的数码变焦。
        camera.switchLens(to: lens)
    }

    // MARK: - AI 风景取景 / AI 美食取景
    private func findSceneGuide() {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        analysisError = nil
        recommendedLens = nil
        dismissAITip()
        let mode = shootingMode
        let selectionRevision = lensSelectionRevision
        let generation = analysisGeneration
        // 本机实际提供的预设焦段：提示词和返回值校验都只用这一份列表。
        let currentID = camera.nearestLens?.id ?? "未知"
        let available = camera.availableLenses.map(\.id)

        Task {
            defer { isAnalyzing = false }
            do {
                let image = try await viewfinderSnapshot()
                let result = mode == .food
                    ? try await PlacementAPIClient.shared.requestFood(
                        image: image, currentLens: currentID, availableLenses: available)
                    : try await PlacementAPIClient.shared.requestLandscape(
                        image: image, currentLens: currentID, availableLenses: available)
                // 请求期间切换了拍摄模式，结果作废。
                guard generation == analysisGeneration, shootingMode == mode else { return }

                withAnimation(.easeInOut(duration: 0.45)) {
                    landscapeGrid = result.compositionGrid == .none ? nil : result.compositionGrid
                    landscapeTip = result.moveTip
                }

                // 用发给 AI 的同一份候选列表校验返回值；不在列表里的倍率不会切镜。
                let candidates = mode == .food
                    ? LensCandidates.forFood(available: available)
                    : LensCandidates.forLandscape(available: available)
                let decision = LensCandidates.decide(
                    recommended: result.recommendedLens, candidates: candidates,
                    currentLens: camera.currentLens?.id,
                    // 请求期间用户手动点过焦段或捏合变焦时，始终尊重手动选择，不再自动切镜。
                    manualSelectionChanged: selectionRevision != lensSelectionRevision)
                let lenses = camera.availableLenses
                switch decision {
                case .autoSwitch(let id):
                    if let target = lenses.first(where: { $0.id == id }), let previous = camera.currentLens {
                        autoSwitchLens(to: target, from: previous, reason: result.reason)
                    }
                case .suggest(let id):
                    // 用户停在两档之间时，AI 也只给建议，不替他切镜——AI 绝不主动使用数码变焦。
                    recommendedLens = lenses.first { $0.id == id }
                    if let reason = result.reason { showAITip(lightTip: nil, reason: reason) }
                case .keep:
                    if let reason = result.reason { showAITip(lightTip: nil, reason: reason) }
                }
            } catch {
                guard generation == analysisGeneration else { return }
                analysisError = error.localizedDescription
            }
        }
    }

    private func autoSwitchLens(to target: CameraLens, from previous: CameraLens, reason: String?) {
        focusDismissal?.cancel()
        focusPoint = nil
        exposureDragStart = nil
        camera.switchLens(to: target)   // 只落在物理焦段上，不会停在数码变焦
        lensSwitchHaptic.impactOccurred()
        autoSwitchGeneration += 1
        let generation = autoSwitchGeneration
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            autoSwitch = AutoLensSwitch(previous: previous, target: target, reason: reason)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard generation == autoSwitchGeneration else { return }
            dismissAutoSwitch()
        }
    }

    private func undoAutoSwitch() {
        guard let info = autoSwitch else { return }
        selectLens(info.previous)
    }

    private func dismissAutoSwitch() {
        autoSwitchGeneration += 1
        guard autoSwitch != nil else { return }
        withAnimation(.easeOut(duration: 0.3)) { autoSwitch = nil }
    }

    private func clearLandscapeGuide() {
        withAnimation(.easeOut(duration: 0.3)) {
            landscapeGrid = nil
            landscapeTip = nil
            analysisError = nil
        }
    }

    private func resetGuidesForModeChange() {
        // 丢弃在途请求的结果，并清掉另一个模式留下的引导。
        analysisGeneration += 1
        isPinchingZoom = false
        clearSilhouette()
        clearLandscapeGuide()
        dismissAutoSwitch()
    }

    private func autoSwitchToast(_ info: AutoLensSwitch) -> some View {
        HStack(spacing: 8) {
            Text("✨ 已自动切至 \(info.target.label)" + (info.reason.map { " · \($0)" } ?? ""))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button("撤销", action: undoAutoSwitch)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.yellow)
                .frame(minWidth: 44, minHeight: 36)
                .accessibilityHint("切回 \(info.previous.label)")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
        .padding(.horizontal, 16)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var landscapeGuideCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "viewfinder").foregroundStyle(.yellow)
            Text(landscapeTip ?? "已显示构图辅助线")
                .font(.subheadline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Button("清除引导", action: clearLandscapeGuide)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(.white.opacity(0.18), in: Capsule())
                .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(.black.opacity(0.5), in: Capsule())
        .padding(.horizontal, 16)
    }

    private func clearSilhouette() {
        silhouette = nil
        isMatch = false
        personBox = nil
        faceBox = nil
        recommendedLens = nil
        dismissAITip()
    }

    // MARK: - AI tip card (light_tip + reason), auto-fades after a few seconds
    private func showAITip(lightTip: String?, reason: String) {
        let parts = [lightTip, reason].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return }
        let generation = aiTipGeneration
        withAnimation(.easeIn(duration: 0.2)) { aiTipText = parts.joined(separator: " · ") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            guard generation == aiTipGeneration else { return }
            dismissAITip()
        }
    }

    private func dismissAITip() {
        aiTipGeneration += 1
        withAnimation(.easeOut(duration: 0.4)) { aiTipText = nil }
    }

    // MARK: - Preview snapshot for API
    /// 发给 AI 的取景截图：只截屏幕上看得见的部分，AI 给出的坐标就是屏幕坐标。
    /// 只用于构图分析，和最终照片无关。
    private func viewfinderSnapshot() async throws -> UIImage {
        guard let image = await camera.previewSnapshot(viewAspect: viewAspect) else {
            throw PlacementAPIError.networkError("取景画面还没准备好，请稍后再试。")
        }
        return UIImage(cgImage: image)
    }

    /// 相册里最新一张照片的小缩略图。没有读取权限时返回 nil，不主动弹权限框。
    private static func latestLibraryThumbnail() async -> CGImage? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let options = PHFetchOptions()
        options.fetchLimit = 1
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        guard let asset = PHAsset.fetchAssets(with: .image, options: options).firstObject else { return nil }
        let request = PHImageRequestOptions()
        request.deliveryMode = .highQualityFormat
        request.resizeMode = .fast
        request.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 160, height: 160),
                                                  contentMode: .aspectFill, options: request) { image, _ in
                continuation.resume(returning: image?.cgImage)
            }
        }
    }

    // MARK: - Capture photo
    private func capturePhoto() {
        guard !isCapturingPhoto else { return }
        // 记录按下快门这一刻的拍摄模式和焦段，精修页和回看页会自动带入。
        let mode = shootingMode
        let lens = camera.zoomLabel
        let token = UUID()
        activeCapture = token
        captureError = nil
        shutterSequence += 1
        shutterHaptic.impactOccurred(intensity: 1)
        shutterHaptic.prepare()
        Task {
            // 传感器一拍完就放开快门；写入相册在后台继续，连拍不用等。
            let release: @MainActor @Sendable () -> Void = { if activeCapture == token { activeCapture = nil } }
            defer { release() }
            do {
                let photo = try await camera.capturePhoto(onReadyForNextShot: release)
                PhotoModeStore.set(mode, for: photo.id, lens: lens)
                // 拍完只更新左下角缩略图，不弹任何页面：连续换角度拍照不能被打断。
                // 想看图时由用户自己点缩略图进入纯净看图态。
                withAnimation(.easeInOut(duration: 0.22)) { capturedPhotos.append(photo) }
            } catch {
                let details = error as NSError
                captureError = "拍照失败：\(details.localizedDescription)"
            }
        }
    }

    // MARK: - Silhouette editing
    private var silhouetteIsEditable: Bool { shootingMode == .portrait && silhouette?.isLocked == false }

    /// 全屏双指捏合的统一入口：预览层和剪影热区上的捏合手势都走这里。
    /// - 剪影未锁定（可编辑）：只缩放剪影，相机不动。
    /// - 剪影已锁定、没有剪影、风景或美食模式：驱动相机在 0.5× ~ 10× 之间平滑连续变焦。
    private func handleZoomPinch(_ pinch: CameraPreviewView.ZoomPinch) {
        pinchActivity.mark()
        switch pinch {
        case .began:
            silhouettePinchScale = 1
            guard !silhouetteIsEditable else { return }
            isPinchingZoom = true
            // 手动变焦优先：之后返回的 AI 建议不再自动切镜。
            lensSelectionRevision += 1
            recommendedLens = nil
            dismissAutoSwitch()
            camera.beginPinchZoom()
        case .changed(let scale):
            if silhouetteIsEditable {
                guard var current = silhouette, !current.isLocked, scale > 0 else { return }
                // 不加动画：每一帧直接改状态，缩放跟手；倍率由 scale(by:) 夹在 0.25x ~ 1.8x。
                current.scale(by: scale / silhouettePinchScale)
                silhouettePinchScale = scale
                silhouette = current
            } else {
                camera.updatePinchZoom(scale: scale)
            }
        case .ended:
            silhouettePinchScale = 1
            guard isPinchingZoom else { return }
            isPinchingZoom = false
            camera.endPinchZoom()
        }
    }

    private func lockSilhouette() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { silhouette?.isLocked = true }
    }
    private func unlockSilhouette() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            silhouette?.isLocked = false
            isMatch = false
        }
    }
    /// 复位：回到 AI 建议的位置和大小。
    private func resetSilhouette() {
        guard var current = silhouette, !current.isLocked else { return }
        current.rect = current.defaultRect
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { silhouette = current }
    }
    private func changePose(_ pose: PoseType) { silhouette?.pose = pose }
}

/// 一次风景模式下的自动切镜，保留切换前焦段用于一键撤销。
private struct AutoLensSwitch: Equatable {
    let previous: CameraLens
    let target: CameraLens
    let reason: String?
}

@MainActor
private struct ViewfinderLevel: View {
    let isEnabled: Bool
    let isInForeground: Bool

    @StateObject private var sensor = LevelSensor()

    var body: some View {
        let roll = sensor.rollDegrees ?? 0
        let isLevel = sensor.rollDegrees != nil && abs(roll) <= 1.5
        Capsule()
            .fill(isLevel ? Color.green : Color.white.opacity(0.45))
            .frame(width: 64, height: 2)
            .rotationEffect(.degrees(isLevel ? 0 : roll))
            .scaleEffect(x: isLevel ? 1.15 : 1, y: 1)
            .animation(.easeOut(duration: 0.15), value: isLevel)
            .opacity(isEnabled ? 1 : 0)
            .onAppear {
                if isEnabled && isInForeground { sensor.start() }
            }
            .onChange(of: isEnabled && isInForeground) { _, shouldMeasure in
                if shouldMeasure { sensor.start() } else { sensor.stop() }
            }
            .onDisappear { sensor.stop() }
    }
}

private struct ShutterButtonStyle: ButtonStyle {
    var prepareHaptic: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.62), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { prepareHaptic() }
            }
    }
}

private struct FocusExposureIndicator: View {
    let bias: Float
    let sunOffset: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(.yellow, lineWidth: 1.5)
                .frame(width: 66, height: 66)
            Capsule().fill(.yellow.opacity(0.65)).frame(width: 1, height: 100)
                .offset(x: sunOffset)
            Image(systemName: "sun.max.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.yellow)
                .padding(3)
                .background(.black.opacity(0.6), in: Circle())
                .offset(x: sunOffset, y: -CGFloat(bias) * 20)
        }
        .accessibilityHidden(true)
    }
}
