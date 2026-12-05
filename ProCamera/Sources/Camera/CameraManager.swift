import AVFoundation
import UIKit
import Photos
import UniformTypeIdentifiers
import AudioToolbox
import ImageIO
import os

// MARK: - Lens definition
/// 一个物理 / 光学品质焦段。
struct CameraLens: Identifiable, Equatable {
    let id: String
    let label: String
    /// 虚拟多摄设备上的 videoZoomFactor（1× 广角对应 `wideZoom`）。
    let zoom: CGFloat
    /// 停在这个焦段上时使用的物理镜头，以及它在上面的 videoZoomFactor。
    /// 虚拟多摄设备在 1× / 2× 只能出 12MP，物理主摄能出 48MP，所以停在焦段上时一律用物理镜头。
    let deviceType: AVCaptureDevice.DeviceType
    let internalZoom: CGFloat
}

struct CapturedPhoto: Identifiable {
    let id: String
    let thumbnail: CGImage?
}

// MARK: - Diagnostic info
struct DiagnosticInfo {
    var lensName: String = "-"
    var focalLength: String = "-"
    var iso: String = "-"
    var shutterSpeed: String = "-"
    var photoResolution: String = "-"
    var sessionError: String? = nil     // non-nil when a runtime error was recovered
}

private enum CameraError: LocalizedError {
    case lensUnavailable
    case cameraNotReady
    case captureInProgress
    case proRAWFormatUnavailable
    case unexpectedPhotoFormat
    case missingPhotoData
    case photoLibrarySaveFailed

    var errorDescription: String? {
        switch self {
        case .lensUnavailable: return "无法切换到所选镜头"
        case .cameraNotReady: return "相机尚未就绪，请稍后重试"
        case .captureInProgress: return "上一张照片仍在处理中"
        case .proRAWFormatUnavailable: return "当前相机没有可用的 Apple ProRAW 像素格式"
        case .unexpectedPhotoFormat: return "相机返回的照片格式与拍摄请求不一致"
        case .missingPhotoData: return "相机未返回有效的照片数据"
        case .photoLibrarySaveFailed: return "保存到系统相册失败"
        }
    }
}

// MARK: - CameraManager
final class CameraManager: NSObject, ObservableObject {

    let session = AVCaptureSession()

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    @Published private(set) var availableLenses: [CameraLens] = []
    /// 当前正好停在某个物理焦段上；手动捏合到两档之间时为 nil。
    @Published private(set) var currentLens: CameraLens?
    /// 当前倍率，以 1× 广角为基准（0.5× ~ 10×）。
    @Published private(set) var zoomFactor: CGFloat = 1
    @Published private(set) var diagnostics = DiagnosticInfo()

    /// 拍照时记进照片标签的焦段文字：停在焦段上用焦段名，否则用精确倍率。
    var zoomLabel: String { currentLens?.label ?? Self.zoomLabel(for: zoomFactor) }

    /// 离当前倍率最近的物理焦段，给 AI 的提示词用（AI 只会推荐物理焦段）。
    var nearestLens: CameraLens? {
        availableLenses.min { abs(log($0.zoom / zoomFactor)) < abs(log($1.zoom / zoomFactor)) }
    }

    /// 精确倍率的显示文字，例如 1.4×、2.6×、10×。
    static func zoomLabel(for factor: CGFloat) -> String {
        let rounded = (factor * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))×" : String(format: "%.1f×", rounded)
    }

    @Published private(set) var supportsProRAW = false
    @Published var useProRAW = false

    var proRAWUnsupportedWarning: String? {
        useProRAW && !supportsProRAW ? "当前焦段不支持 ProRAW，已自动使用 HEIF" : nil
    }

    var videoSampleHandler: ((CMSampleBuffer) -> Void)?

    private struct PendingCapture {
        let id: Int64
        let isProRAW: Bool
        let continuation: CheckedContinuation<CapturedPhoto, Error>
        var photo: Result<(data: Data, isRaw: Bool), Error>?
    }

    // Owned by sessionQueue. Input and zoom changes wait for the final capture callback.
    private var pendingCapture: PendingCapture?
    private var pendingLens: CameraLens?
    private var pendingZoom: CGFloat?
    /// 虚拟多摄设备上 1× 广角对应的 videoZoomFactor。
    private var wideZoom: CGFloat = 1
    /// 双指捏合起点的设备倍率。
    private var pinchBase: CGFloat?
    private var lensCatalog: [CameraLens] = []
    /// 连续变焦用的虚拟多摄设备；没有多摄的机型上就是主摄本身。
    private var virtualDevice: AVCaptureDevice?
    /// 当前输入对应的物理焦段（输入是虚拟多摄设备时为 nil）。
    private var attachedLens: CameraLens?
    private let sessionQueue = DispatchQueue(label: "com.procamera.session", qos: .userInitiated)
    private let photoProcessingQueue = DispatchQueue(label: "com.procamera.photo", qos: .userInitiated)

    // MARK: - Setup
    func setup() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                defer { cont.resume() }
                guard !self.session.outputs.contains(self.photoOutput) else { return }
                do {
                    try self.configureSession()
                    self.refreshPhotoOutputFormatsIfNeeded()
                    self.observeSessionErrors()
                    self.session.startRunning()
                    self.publishConfiguration()
                } catch {
                    DispatchQueue.main.async { self.diagnostics.sessionError = error.localizedDescription }
                }
            }
        }
    }

    // MARK: - Initial session configuration (sessionQueue)
    private func configureSession() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo

        virtualDevice = Self.discoverVirtualDevice()
        buildLensCatalog()
        guard let lens = lensCatalog.first(where: { $0.id == "1x" }) ?? lensCatalog.first else {
            throw CameraError.lensUnavailable
        }
        try attachInput(device: physicalDevice(for: lens), zoom: lens.internalZoom)
        attachedLens = lens

        videoOutput.setSampleBufferDelegate(self,
            queue: DispatchQueue(label: "com.procamera.video", qos: .userInteractive))
        videoOutput.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        guard session.canAddOutput(photoOutput) else { throw CameraError.cameraNotReady }
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .quality
        applyPhotoOutputFormats()
    }

    // MARK: - Input switching (sessionQueue)
    // 停在某个焦段上：输入是该焦段的物理镜头（1× / 2× 用主摄，48MP）。
    // 手动连续变焦：输入换成虚拟多摄设备（三摄优先，其次双广角、双摄），0.5× ~ 10× 连续可调。

    /// 连续变焦用的虚拟多摄设备；没有多摄的机型退到主摄本身。
    private static func discoverVirtualDevice() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .back)
        return types.compactMap { type in
            discovery.devices.first { $0.deviceType == type }
        }.first
    }

    private func physicalDevice(for lens: CameraLens) -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [lens.deviceType], mediaType: .video, position: .back).devices.first
    }

    private var inputIsVirtualDevice: Bool {
        currentDeviceOnSessionQueue()?.uniqueID == virtualDevice?.uniqueID
    }

    /// 换输入（必须在 begin/commit 之间调用）并设置它在上面的 videoZoomFactor。
    private func attachInput(device: AVCaptureDevice?, zoom: CGFloat) throws {
        guard let device else { throw CameraError.lensUnavailable }
        let previous = session.inputs.first as? AVCaptureDeviceInput
        if previous?.device.uniqueID != device.uniqueID {
            let input = try AVCaptureDeviceInput(device: device)
            if let previous { session.removeInput(previous) }
            guard session.canAddInput(input) else {
                if let previous, session.canAddInput(previous) { session.addInput(previous) }
                throw CameraError.lensUnavailable
            }
            session.addInput(input)
        }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.videoZoomFactor = max(device.minAvailableVideoZoomFactor,
                                     min(zoom, device.maxAvailableVideoZoomFactor))
    }

    /// 把输入换成某个焦段对应的物理镜头。
    private func attachPhysical(_ lens: CameraLens) {
        // 拍照进行中不换镜头，等这一张拍完再换。
        guard pendingCapture == nil else { pendingLens = lens; return }
        pendingZoom = nil
        session.beginConfiguration()
        do {
            try attachInput(device: physicalDevice(for: lens), zoom: lens.internalZoom)
            applyPhotoOutputFormats()
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.diagnostics.sessionError = error.localizedDescription }
            return
        }
        attachedLens = lens
        refreshPhotoOutputFormatsIfNeeded()
        publishConfiguration()
    }

    /// 把输入换成虚拟多摄设备，倍率对齐到当前物理镜头上的倍率。
    private func attachVirtual() {
        guard pendingCapture == nil, let virtual = virtualDevice else { return }
        let current = currentDeviceOnSessionQueue()?.videoZoomFactor ?? 1
        let zoom = attachedLens.map { current * $0.zoom / $0.internalZoom } ?? wideZoom
        session.beginConfiguration()
        do {
            try attachInput(device: virtual, zoom: zoom)
            applyPhotoOutputFormats()
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.diagnostics.sessionError = error.localizedDescription }
            return
        }
        attachedLens = nil
        refreshPhotoOutputFormatsIfNeeded()
        publishConfiguration()
    }

    // MARK: - Build lens catalog (sessionQueue)
    private func buildLensCatalog() {
        guard let device = virtualDevice else { return }
        let constituents = device.constituentDevices
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let hasUltraWide = constituents.contains { $0.deviceType == .builtInUltraWideCamera }
        let hasTelephoto = constituents.contains { $0.deviceType == .builtInTelephotoCamera }
        // 虚拟设备上 zoomFactor 1.0 是超广角，第一个切换点就是广角主摄；没有超广角时 1.0 就是主摄。
        wideZoom = hasUltraWide ? (switchOvers.first ?? 2) : 1

        var lenses: [CameraLens] = []
        if hasUltraWide {
            lenses.append(CameraLens(id: "0.5x", label: "0.5×", zoom: 1,
                                     deviceType: .builtInUltraWideCamera, internalZoom: 1))
        }
        lenses.append(CameraLens(id: "1x", label: "1×", zoom: wideZoom,
                                 deviceType: .builtInWideAngleCamera, internalZoom: 1))
        let teleZoom = hasTelephoto ? switchOvers.last : nil
        // 2× 是主摄传感器中央的裁切（光学品质）；长焦正好落在 2× 时两者是同一个焦段。
        if teleZoom.map({ abs($0 - wideZoom * 2) > 0.01 }) ?? true {
            lenses.append(CameraLens(id: "2x", label: "2×", zoom: wideZoom * 2,
                                     deviceType: .builtInWideAngleCamera, internalZoom: 2))
        }
        if let teleZoom {
            lenses.append(Self.teleLens(zoom: teleZoom, wideZoom: wideZoom,
                                        deviceType: .builtInTelephotoCamera))
        }
        lenses.sort { $0.zoom < $1.zoom }
        lensCatalog = lenses
        // Publish to UI (async – UI only); sessionQueue keeps its own copy in lensCatalog.
        DispatchQueue.main.async { self.availableLenses = lenses }
    }

    private static func teleLens(zoom: CGFloat, wideZoom: CGFloat,
                                 deviceType: AVCaptureDevice.DeviceType) -> CameraLens {
        let ratio = zoom / wideZoom
        let rounded = ratio.rounded()
        if abs(ratio - rounded) < 0.05 {
            return CameraLens(id: "\(Int(rounded))x", label: "\(Int(rounded))×", zoom: zoom,
                              deviceType: deviceType, internalZoom: 1)
        }
        let text = String(format: "%.1f", ratio)
        return CameraLens(id: "\(text)x", label: "\(text)×", zoom: zoom,
                          deviceType: deviceType, internalZoom: 1)
    }

    // MARK: - Zoom (sessionQueue)
    // 0.5× ~ 10× 连续可调；AI 的自动切镜只会把倍率落在某个物理焦段上，不会主动使用数码变焦。

    /// 一键回弹到某个物理 / 光学品质焦段。
    func switchLens(to lens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self, self.session.outputs.contains(self.photoOutput) else { return }
            self.pinchBase = nil
            guard self.inputIsVirtualDevice else {
                self.attachPhysical(lens)   // 物理镜头之间直接换，和 V0.7 一样
                return
            }
            // 虚拟设备上先平滑变焦到目标倍率，再换成物理镜头。
            self.applyZoom(lens.zoom, animated: true)
            self.sessionQueue.asyncAfter(deadline: .now() + 0.4) {
                // 捏合已经开始或拍照还没结束：先不换。
                guard self.pinchBase == nil, self.pendingCapture == nil, self.inputIsVirtualDevice else { return }
                self.attachPhysical(lens)
            }
        }
    }

    /// 双指捏合开始：换到虚拟多摄设备并记下当前倍率作为起点（如果正在平滑变焦，就从实际位置接上）。
    func beginPinchZoom() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.outputs.contains(self.photoOutput) else { return }
            if !self.inputIsVirtualDevice { self.attachVirtual() }
            guard let device = self.currentDeviceOnSessionQueue() else { return }
            self.pinchBase = device.videoZoomFactor
        }
    }

    /// 双指捏合进行中，每帧调用。`scale` 是相对手势起点的倍率。
    func updatePinchZoom(scale: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let base = self.pinchBase else { return }
            self.applyZoom(base * scale, animated: false)
        }
    }

    func endPinchZoom() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.pinchBase = nil
            // 正好捏到某个焦段上：换回物理镜头，保住 48MP。
            guard self.inputIsVirtualDevice, self.pendingCapture == nil,
                  let zoom = self.currentDeviceOnSessionQueue()?.videoZoomFactor,
                  let lens = self.lensCatalog.first(where: { abs($0.zoom - zoom) < 0.02 }) else { return }
            self.attachPhysical(lens)
        }
    }

    private func applyZoom(_ requested: CGFloat, animated: Bool) {
        guard inputIsVirtualDevice, let device = currentDeviceOnSessionQueue(), requested.isFinite else { return }
        // 拍照进行中不改焦距，等这一张拍完再切，避免拍到变焦过程中的画面。
        if pendingCapture != nil { pendingZoom = requested; return }
        pendingZoom = nil
        let lower = max(1, device.minAvailableVideoZoomFactor)
        let upper = max(lower, min(device.maxAvailableVideoZoomFactor, wideZoom * 10))
        let target = min(upper, max(lower, requested))
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if animated {
                // rate 的单位是「每秒放大几倍」，按距离换算，让每次切镜都落在 0.3 秒左右。
                let stops = abs(log2(target / max(device.videoZoomFactor, 0.0001)))
                device.ramp(toVideoZoomFactor: target, withRate: Float(max(2.5, stops / 0.3)))
            } else {
                // 直接赋值会取消进行中的平滑变焦，捏合手势随时可以接管。
                device.videoZoomFactor = target
            }
        } catch {
            print("CameraManager.applyZoom: \(error)")
            return
        }
        publishZoom(target, device: device)
    }

    private func publishZoom(_ deviceZoom: CGFloat, device: AVCaptureDevice) {
        // 物理镜头上的倍率要换算成虚拟设备上的倍率（主摄 1.0 对应虚拟设备的 2.0），再判断停在哪个焦段。
        let virtualZoom: CGFloat
        if inputIsVirtualDevice {
            virtualZoom = deviceZoom
        } else if let lens = attachedLens {
            virtualZoom = deviceZoom * lens.zoom / lens.internalZoom
        } else {
            virtualZoom = wideZoom
        }
        let display = virtualZoom / wideZoom
        let lens = lensCatalog.first { abs($0.zoom - virtualZoom) < 0.02 }
        let focal = Self.equivalentFocalLength(for: device)
        DispatchQueue.main.async {
            self.zoomFactor = display
            self.currentLens = lens
            self.diagnostics.focalLength = focal
        }
    }

    // MARK: - Photo output format configuration
    // Must be called INSIDE a session begin/commit block, on sessionQueue.
    private func applyPhotoOutputFormats() {
        guard let device = currentDeviceOnSessionQueue() else { return }

        // Prepare ProRAW when the graph is configured. The UI toggle only chooses the next shot's format.
        let supported = photoOutput.isAppleProRAWSupported
        if photoOutput.isAppleProRAWEnabled != supported {
            photoOutput.isAppleProRAWEnabled = supported
        }

        // The .photo preset selects the input's active format.
        if let dimensions = largestPhotoDimensions(for: device) {
            let previous = photoOutput.maxPhotoDimensions
            if dimensions.width != previous.width || dimensions.height != previous.height {
                photoOutput.maxPhotoDimensions = dimensions
            }
        }
    }

    private func refreshPhotoOutputFormatsIfNeeded() {
        guard let device = currentDeviceOnSessionQueue() else { return }
        let limit = photoOutput.maxPhotoDimensions
        let dimensionsChanged = largestPhotoDimensions(for: device).map {
            $0.width != limit.width || $0.height != limit.height
        } ?? false
        // A committed input change can select a different active format under the .photo preset.
        guard dimensionsChanged || photoOutput.isAppleProRAWEnabled != photoOutput.isAppleProRAWSupported else { return }
        session.beginConfiguration()
        applyPhotoOutputFormats()
        session.commitConfiguration()
    }

    private func largestPhotoDimensions(for device: AVCaptureDevice) -> CMVideoDimensions? {
        device.activeFormat.supportedMaxPhotoDimensions.max {
            $0.width * $0.height < $1.width * $1.height
        }
    }

    private func publishConfiguration() {
        guard let device = currentDeviceOnSessionQueue() else { return }
        let name = device.localizedName
        let supportsProRAW = photoOutput.isAppleProRAWSupported && photoOutput.isAppleProRAWEnabled
        let dimensions = photoOutput.maxPhotoDimensions
        DispatchQueue.main.async {
            self.diagnostics.lensName = name
            self.supportsProRAW = supportsProRAW
            self.diagnostics.photoResolution = "\(dimensions.width)×\(dimensions.height)"
            self.diagnostics.sessionError = nil
        }
        publishZoom(device.videoZoomFactor, device: device)
    }

    private func currentDeviceOnSessionQueue() -> AVCaptureDevice? {
        (session.inputs.first as? AVCaptureDeviceInput)?.device
    }

    // MARK: - Diagnostics (sessionQueue)
    /// 等效 35mm 焦距。虚拟设备的 videoFieldOfView 是 zoomFactor 1.0 时的视角，乘上当前倍率即可。
    private static func equivalentFocalLength(for device: AVCaptureDevice) -> String {
        let fovRad = Double(device.activeFormat.videoFieldOfView) * .pi / 180.0
        guard fovRad > 0 else { return "-" }
        let mm = 36.0 / (2.0 * tan(fovRad / 2.0)) * Double(device.videoZoomFactor)
        return "\(Int(mm.rounded()))mm (等效)"
    }

    func updateExposureDiagnostics() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDeviceOnSessionQueue() else { return }
            let iso = Int(device.iso)
            let shutter = device.exposureDuration
            let shutterStr = shutter.seconds < 1
                ? "1/\(Int(1.0 / shutter.seconds))s"
                : String(format: "%.1fs", shutter.seconds)
            DispatchQueue.main.async {
                self.diagnostics.iso = "ISO \(iso)"
                self.diagnostics.shutterSpeed = shutterStr
            }
        }
    }

    // MARK: - Point-of-interest focus & exposure (called from UI with normalised coords)
    func focusAndExpose(at point: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDeviceOnSessionQueue() else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported,
                   device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = point
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported,
                   device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .autoExpose
                }
                self.applyExposureBias(0, to: device)
            } catch {
                print("CameraManager.focusAndExpose: \(error)")
            }
        }
    }

    func setExposureBias(_ bias: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDeviceOnSessionQueue() else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                self.applyExposureBias(bias, to: device)
            } catch {
                print("CameraManager.setExposureBias: \(error)")
            }
        }
    }

    private func applyExposureBias(_ bias: Float, to device: AVCaptureDevice) {
        let safeBias = min(2, max(-2, bias))
        let supportedBias = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, safeBias))
        device.setExposureTargetBias(supportedBias, completionHandler: nil)
    }

    // MARK: - Capture photo
    @MainActor
    func capturePhoto() async throws -> CapturedPhoto {
        let wantsProRAW = useProRAW
        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                guard self.pendingCapture == nil else {
                    continuation.resume(throwing: CameraError.captureInProgress)
                    return
                }
                do {
                    let settings = try self.buildPhotoSettings(wantsProRAW: wantsProRAW)
                    self.pendingCapture = PendingCapture(id: settings.uniqueID,
                                                         isProRAW: settings.rawPhotoPixelFormatType != 0,
                                                         continuation: continuation)
                    if #available(iOS 18.0, *), self.photoOutput.isShutterSoundSuppressionSupported {
                        settings.isShutterSoundSuppressionEnabled = true
                        DispatchQueue.main.async { AudioServicesPlaySystemSound(1108) }
                    }
                    self.photoOutput.capturePhoto(with: settings, delegate: self)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func buildPhotoSettings(wantsProRAW: Bool) throws -> AVCapturePhotoSettings {
        guard session.isRunning, !session.isInterrupted,
              let connection = photoOutput.connection(with: .video), connection.isActive,
              let device = currentDeviceOnSessionQueue() else { throw CameraError.cameraNotReady }

        let outputLimit = photoOutput.maxPhotoDimensions
        guard let dimensions = device.activeFormat.supportedMaxPhotoDimensions
            .filter({ $0.width <= outputLimit.width && $0.height <= outputLimit.height })
            .max(by: {
                $0.width * $0.height < $1.width * $1.height
            }) else { throw CameraError.cameraNotReady }

        let settings: AVCapturePhotoSettings
        if wantsProRAW && photoOutput.isAppleProRAWSupported {
            guard photoOutput.isAppleProRAWEnabled,
                  let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                      AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                  }) else { throw CameraError.proRAWFormatUnavailable }
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            let rawThumbnailCodecs = settings.availableRawEmbeddedThumbnailPhotoCodecTypes
            let preferredCodecs = [AVVideoCodecType.jpeg] + photoOutput.availablePhotoCodecTypes
            if let codec = preferredCodecs.first(where: rawThumbnailCodecs.contains) ?? rawThumbnailCodecs.first {
                // RAW embeds its own thumbnail in the DNG, with no processed capture callback.
                let scale = min(1, 2560.0 / Double(max(dimensions.width, dimensions.height)))
                settings.rawEmbeddedThumbnailPhotoFormat = [
                    AVVideoCodecKey: codec,
                    AVVideoWidthKey: Int(Double(dimensions.width) * scale),
                    AVVideoHeightKey: Int(Double(dimensions.height) * scale)
                ]
            }
        } else {
            let codecs = photoOutput.availablePhotoCodecTypes
            let codec: AVVideoCodecType = codecs.contains(.hevc) ? .hevc : .jpeg
            guard codecs.contains(codec) else { throw CameraError.cameraNotReady }
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
        }
        settings.maxPhotoDimensions = dimensions
        settings.photoQualityPrioritization = .balanced
        return settings
    }

    // MARK: - Session runtime-error recovery
    private func observeSessionErrors() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionRuntimeError(_:)),
            name: .AVCaptureSessionRuntimeError,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionInterruption(_:)),
            name: .AVCaptureSessionWasInterrupted,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionInterruptionEnded(_:)),
            name: .AVCaptureSessionInterruptionEnded,
            object: session
        )
    }

    @objc private func handleSessionRuntimeError(_ note: Notification) {
        guard let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError else { return }
        let msg = "会话错误: \(error.localizedDescription)"
        DispatchQueue.main.async { self.diagnostics.sessionError = msg }

        // Attempt recovery for media-services-reset errors
        if error.code == .mediaServicesWereReset {
            sessionQueue.async { [weak self] in
                self?.session.startRunning()
            }
        } else {
            sessionQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { self.diagnostics.sessionError = nil }
            }
        }
    }

    @objc private func handleSessionInterruption(_ note: Notification) {
        if let reasonVal = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
           let reason = AVCaptureSession.InterruptionReason(rawValue: reasonVal) {
            let msg: String
            switch reason {
            case .audioDeviceInUseByAnotherClient:  msg = "音频设备被占用"
            case .videoDeviceInUseByAnotherClient:  msg = "摄像头被占用"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: msg = "分屏模式下摄像头不可用"
            case .videoDeviceNotAvailableDueToSystemPressure: msg = "系统负载过高，摄像头暂停"
            default: msg = "摄像头中断"
            }
            DispatchQueue.main.async { self.diagnostics.sessionError = msg }
        }
    }

    @objc private func handleSessionInterruptionEnded(_ note: Notification) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.session.isRunning { self.session.startRunning() }
        }
        DispatchQueue.main.async { self.diagnostics.sessionError = nil }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate
extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        videoSampleHandler?(sampleBuffer)
        updateExposureDiagnostics()
    }
}

// MARK: - AVCapturePhotoCaptureDelegate
extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        photoProcessingQueue.async {
            let result: Result<(data: Data, isRaw: Bool), Error>
            if let error {
                result = .failure(error)
            } else if let data = photo.fileDataRepresentation(), !data.isEmpty {
                result = .success((data, photo.isRawPhoto))
            } else {
                result = .failure(CameraError.missingPhotoData)
            }
            self.sessionQueue.async {
                guard self.pendingCapture?.id == id, self.pendingCapture?.photo == nil else { return }
                self.pendingCapture?.photo = result
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        // Follow file-data processing for this request before releasing its capture slot.
        photoProcessingQueue.async {
            self.sessionQueue.async { self.finishCapture(id: id, error: error) }
        }
    }

    private func finishCapture(id: Int64, error: Error?) {
        guard let capture = pendingCapture, capture.id == id else { return }
        pendingCapture = nil
        defer {
            if let lens = pendingLens {
                pendingLens = nil
                attachPhysical(lens)
            }
            if let zoom = pendingZoom {
                pendingZoom = nil
                applyZoom(zoom, animated: false)
            }
        }

        do {
            guard let result = capture.photo else { throw error ?? CameraError.missingPhotoData }
            let photo = try result.get()
            if let error { throw error }
            guard photo.isRaw == capture.isProRAW else { throw CameraError.unexpectedPhotoFormat }

            let assetID = OSAllocatedUnfairLock(initialState: Optional<String>.none)
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                if capture.isProRAW {
                    if #available(iOS 18.0, *) {
                        options.uniformTypeIdentifier = UTType.dng.identifier
                    } else {
                        options.uniformTypeIdentifier = AVFileType.dng.rawValue
                    }
                }
                request.addResource(with: .photo, data: photo.data, options: options)
                assetID.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
            } completionHandler: { success, error in
                guard success, let id = assetID.withLock({ $0 }) else {
                    capture.continuation.resume(throwing: error ?? CameraError.photoLibrarySaveFailed)
                    return
                }
                self.photoProcessingQueue.async {
                    let source = CGImageSourceCreateWithData(photo.data as CFData, nil)
                    let thumbnail = source.flatMap {
                        CGImageSourceCreateThumbnailAtIndex($0, CGImageSourceGetPrimaryImageIndex($0), [
                            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: 240
                        ] as CFDictionary)
                    }
                    capture.continuation.resume(returning: CapturedPhoto(id: id, thumbnail: thumbnail))
                }
            }
        } catch {
            capture.continuation.resume(throwing: error)
        }
    }
}
