import AVFoundation
import UIKit
import Photos
import UniformTypeIdentifiers
import AudioToolbox
import ImageIO
import os

// MARK: - Lens definition
struct CameraLens: Identifiable, Equatable {
    let id: String
    let label: String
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
    @Published private(set) var currentLens: CameraLens?
    @Published private(set) var diagnostics = DiagnosticInfo()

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

    // Owned by sessionQueue. Lens changes wait for the final capture callback.
    private var pendingCapture: PendingCapture?
    private var pendingLens: CameraLens?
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
                    let lens = try self.configureSession()
                    self.refreshPhotoOutputFormatsIfNeeded()
                    self.observeSessionErrors()
                    self.session.startRunning()
                    self.publishConfiguration(for: lens)
                } catch {
                    DispatchQueue.main.async { self.diagnostics.sessionError = error.localizedDescription }
                }
            }
        }
    }

    // MARK: - Build lens catalog (sessionQueue)
    // Returns the lens list directly so configureSession() can use it immediately
    // without waiting for the @Published availableLenses to propagate to the main thread.
    @discardableResult
    private func buildLensCatalog() -> [CameraLens] {
        let backTypes: [AVCaptureDevice.DeviceType] = [
            .builtInUltraWideCamera,
            .builtInWideAngleCamera,
            .builtInTelephotoCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: backTypes, mediaType: .video, position: .back)
        var lenses: [CameraLens] = []

        for device in discovery.devices {
            switch device.deviceType {
            case .builtInUltraWideCamera:
                lenses.append(CameraLens(id: "0.5x", label: "0.5×",
                                         deviceType: .builtInUltraWideCamera, internalZoom: 1.0))
            case .builtInWideAngleCamera:
                lenses.append(CameraLens(id: "1x", label: "1×",
                                         deviceType: .builtInWideAngleCamera, internalZoom: 1.0))
                let optZoom = bestOpticalZoom(for: device)
                lenses.append(CameraLens(id: "2x", label: "2×",
                                         deviceType: .builtInWideAngleCamera, internalZoom: optZoom))
            case .builtInTelephotoCamera:
                lenses.append(CameraLens(id: "5x", label: "5×",
                                         deviceType: .builtInTelephotoCamera, internalZoom: 1.0))
            default: break
            }
        }
        let order = ["0.5x", "1x", "2x", "5x"]
        lenses.sort { order.firstIndex(of: $0.id) ?? 99 < order.firstIndex(of: $1.id) ?? 99 }
        // Publish to UI (async – UI only), but also return synchronously for session setup
        DispatchQueue.main.async { self.availableLenses = lenses }
        return lenses
    }

    private func bestOpticalZoom(for device: AVCaptureDevice) -> CGFloat {
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        return switchOvers.first(where: { $0 > 1.0 }) ?? 2.0
    }

    // MARK: - Initial session configuration (sessionQueue)
    private func configureSession() throws -> CameraLens {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo

        // Use the synchronously-returned lens list — availableLenses on the main thread
        // may not yet reflect these values when configureSession() runs on sessionQueue.
        let lenses = buildLensCatalog()
        guard let lens = lenses.first(where: { $0.id == "1x" }) ?? lenses.first else {
            throw CameraError.lensUnavailable
        }
        try attachDevice(lens: lens)

        videoOutput.setSampleBufferDelegate(self,
            queue: DispatchQueue(label: "com.procamera.video", qos: .userInteractive))
        videoOutput.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        guard session.canAddOutput(photoOutput) else { throw CameraError.cameraNotReady }
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .quality
        applyPhotoOutputFormats()
        return lens
    }

    // MARK: - Attach physical device (called inside begin/commit, on sessionQueue)
    private func attachDevice(lens: CameraLens) throws {
        guard let device = AVCaptureDevice.DiscoverySession(
            deviceTypes: [lens.deviceType], mediaType: .video, position: .back
        ).devices.first else { throw CameraError.lensUnavailable }

        let previous = session.inputs.first as? AVCaptureDeviceInput
        var replacement: AVCaptureDeviceInput?
        if previous?.device.uniqueID != device.uniqueID {
            let input = try AVCaptureDeviceInput(device: device)
            if let previous { session.removeInput(previous) }
            guard session.canAddInput(input) else {
                if let previous, session.canAddInput(previous) { session.addInput(previous) }
                throw CameraError.lensUnavailable
            }
            session.addInput(input)
            replacement = input
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let clamped = max(device.minAvailableVideoZoomFactor,
                              min(lens.internalZoom, device.maxAvailableVideoZoomFactor))
            device.videoZoomFactor = clamped
        } catch {
            if let replacement {
                session.removeInput(replacement)
                if let previous, session.canAddInput(previous) { session.addInput(previous) }
            }
            throw error
        }
    }

    // MARK: - Lens switching (wraps begin/commit on sessionQueue)
    func switchLens(to lens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.pendingCapture != nil {
                self.pendingLens = lens
                return
            }
            self.switchLensOnSessionQueue(to: lens)
        }
    }

    private func switchLensOnSessionQueue(to lens: CameraLens) {
        guard session.outputs.contains(photoOutput) else { return }
        session.beginConfiguration()
        do {
            try attachDevice(lens: lens)
            applyPhotoOutputFormats()
            session.commitConfiguration()
            refreshPhotoOutputFormatsIfNeeded()
            publishConfiguration(for: lens)
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.diagnostics.sessionError = error.localizedDescription }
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

    private func publishConfiguration(for lens: CameraLens) {
        if let device = currentDeviceOnSessionQueue() { updateDiagnostics(device: device) }
        let supportsProRAW = photoOutput.isAppleProRAWSupported && photoOutput.isAppleProRAWEnabled
        let dimensions = photoOutput.maxPhotoDimensions
        DispatchQueue.main.async {
            self.currentLens = lens
            self.supportsProRAW = supportsProRAW
            self.diagnostics.photoResolution = "\(dimensions.width)×\(dimensions.height)"
            self.diagnostics.sessionError = nil
        }
    }

    private func currentDeviceOnSessionQueue() -> AVCaptureDevice? {
        (session.inputs.first as? AVCaptureDeviceInput)?.device
    }

    // MARK: - Diagnostics (sessionQueue)
    private func updateDiagnostics(device: AVCaptureDevice) {
        let name = device.localizedName
        // Derive 35mm-equivalent focal length from videoFieldOfView (dynamic per activeFormat)
        let fovDeg = Double(device.activeFormat.videoFieldOfView)
        let fovRad = fovDeg * .pi / 180.0
        let eqMM: Int
        if fovRad > 0 {
            eqMM = Int((36.0 / (2.0 * tan(fovRad / 2.0))).rounded())
        } else {
            switch device.deviceType {
            case .builtInUltraWideCamera:   eqMM = 13
            case .builtInWideAngleCamera:   eqMM = 24
            case .builtInTelephotoCamera:   eqMM = 120
            default:                         eqMM = 0
            }
        }
        let focal = eqMM > 0 ? "\(eqMM)mm (等效)" : "-"
        DispatchQueue.main.async {
            self.diagnostics.lensName = name
            self.diagnostics.focalLength = focal
        }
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
                switchLensOnSessionQueue(to: lens)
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
