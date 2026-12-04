import Photos
import SwiftUI
import UniformTypeIdentifiers

/// Keeps an original or exported file alive while preview, export, or share is using it.
final class TemporaryPhotoFile: Identifiable, Sendable {
    let url: URL
    private let directory: URL

    init(filename: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = (filename as NSString).lastPathComponent
        url = directory.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "照片" : name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func original(from asset: PHAsset) async throws -> TemporaryPhotoFile {
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else {
            throw RetouchError.originalUnavailable
        }
        try Task.checkCancellation()
        let file = try TemporaryPhotoFile(filename: resource.originalFilename)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: file.url, options: options) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        try Task.checkCancellation()
        return file
    }
}

@MainActor
final class RetouchSession: ObservableObject {
    @Published private(set) var assetID: String?
    @Published private(set) var recipe = RetouchRecipe()
    @Published private(set) var original: UIImage?
    @Published private(set) var edited: UIImage?
    @Published private(set) var isPreparing = false
    @Published private(set) var isTuning = false
    @Published private(set) var isSaving = false
    @Published private(set) var message: String?
    @Published private(set) var savedFile: TemporaryPhotoFile?
    /// 当前照片的场景模式：优先使用拍摄时记录的标签，否则按是否识别到人物推断，可在精修页手动切换。
    @Published private(set) var mode: ShootingMode = .portrait
    /// 最近一次 AI 调参实际参考了哪些个性化信息，用于界面说明。
    @Published private(set) var aiContextSummary: String?

    private let engine = RetouchEngine()
    private var source: TemporaryPhotoFile?
    private var prepared: RetouchPreview?
    private var generation = UUID()
    private var pendingRecipe: RetouchRecipe?
    private var renderTask: Task<Void, Never>?
    private var aiTask: Task<Void, Never>?
    private var aiRequestID: UUID?
    private var modeIsKnown = false

    var canEdit: Bool { prepared != nil && !isSaving }
    var canSave: Bool { canEdit && recipe.hasEffect }
    var hasPortrait: Bool { prepared?.mask != nil }
    var sourceFormat: String? { prepared?.sourceFormat }
    var previewLongEdge: Int? { prepared.map { max($0.original.width, $0.original.height) } }

    func load(assetID requestedID: String?, asset: PHAsset?) async {
        guard !isSaving else { return }
        let loadID = UUID()
        generation = loadID
        renderTask?.cancel()
        renderTask = nil
        pendingRecipe = nil
        cancelAI()
        assetID = requestedID
        recipe = RetouchRecipe()
        source = nil
        prepared = nil
        original = nil
        edited = nil
        savedFile = nil
        message = nil
        aiContextSummary = nil
        let storedMode = requestedID.flatMap(PhotoModeStore.mode(for:))
        mode = storedMode ?? .portrait
        modeIsKnown = storedMode != nil
        isPreparing = asset != nil
        guard let asset else {
            if requestedID != nil { message = RetouchError.originalUnavailable.localizedDescription }
            return
        }

        defer { if generation == loadID { isPreparing = false } }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let file = try await TemporaryPhotoFile.original(from: asset)
            let preview = try await engine.prepare(source: file.url)
            guard generation == loadID, !Task.isCancelled else { return }
            source = file
            prepared = preview
            // 没有拍摄标签的历史照片：识别到人物按人像处理，否则按风景/静物处理。
            if !modeIsKnown { mode = preview.mask != nil ? .portrait : .landscape }
            original = UIImage(cgImage: preview.original)
            queuePreview()
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadID else { return }
            message = "无法准备精修：\(error.localizedDescription)"
        }
    }

    func select(_ style: RetouchStyle) {
        guard !isSaving, recipe.style != style || recipe.tuning != nil else { return }
        cancelAI()
        recipe = RetouchRecipe(style: style, strength: recipe.strength)
        edited = nil
        savedFile = nil
        message = nil
        queuePreview()
    }

    func setStrength(_ strength: Double) {
        guard canEdit, recipe.strength != strength else { return }
        recipe.strength = min(1, max(0, strength))
        savedFile = nil
        queuePreview()
    }

    func resetToDefaults() {
        guard canEdit else { return }
        cancelAI()
        recipe = RetouchRecipe()
        edited = nil
        savedFile = nil
        message = nil
        queuePreview()
    }

    /// 手动切换人像 / 风景标签，并记住该照片的选择，方便对历史照片生效。
    func setMode(_ newMode: ShootingMode) {
        modeIsKnown = true
        guard mode != newMode else { return }
        mode = newMode
        if let assetID { PhotoModeStore.set(newMode, for: assetID) }
    }

    func requestAI() {
        guard canEdit, let prepared, aiTask == nil else { return }
        let context = RetouchAIContext(mode: mode,
                                       preference: AestheticProfile.text(for: mode),
                                       history: RetouchMemoryStore.shared.recent(for: mode, limit: 3))
        let requestID = UUID()
        aiRequestID = requestID
        isTuning = true
        message = nil
        aiTask = Task { [weak self, engine] in
            defer {
                if let self, self.aiRequestID == requestID { self.cancelAI() }
            }
            do {
                let jpeg = try await engine.aiJPEG(prepared)
                let tuning = try await PlacementAPIClient.shared.requestRetouchTuning(jpeg: jpeg, context: context)
                guard let self, self.aiRequestID == requestID, !Task.isCancelled else { return }
                self.aiContextSummary = context.summary
                self.recipe = RetouchRecipe(style: tuning.style, strength: self.recipe.strength, tuning: tuning)
                self.edited = nil
                self.savedFile = nil
                self.queuePreview()
            } catch {
                guard let self, self.aiRequestID == requestID, !Task.isCancelled else { return }
                self.message = "AI 调参失败：\(error.localizedDescription)"
            }
        }
    }

    func save() async {
        guard canSave, let source, let prepared else { return }
        cancelAI()
        let recipe = recipe
        isSaving = true
        message = nil
        defer { isSaving = false }
        do {
            let file = try TemporaryPhotoFile(filename: "ProCamera-精修.heic")
            try await engine.export(source: source.url, destination: file.url, prepared: prepared, recipe: recipe)
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.heic.identifier
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file.url, options: options)
            }
            savedFile = file
            remember(recipe: recipe, prepared: prepared)
        } catch {
            message = "保存精修图失败：\(error.localizedDescription)"
        }
    }

    /// 保存即学习：把这张成片实际生效的参数记入本地记忆库。
    private func remember(recipe: RetouchRecipe, prepared: RetouchPreview) {
        let tuning = recipe.tuning
        let hasMask = prepared.mask != nil
        // 未使用 AI 调参时，记录引擎按预设实际采用的数值。
        let subjectEV = tuning?.subjectEV ?? (hasMask ? prepared.lighting?.subjectLift ?? 0 : 0)
        let backgroundEV = tuning?.backgroundEV ?? (hasMask && recipe.style == .cinematic ? -0.15 : 0)
        RetouchMemoryStore.shared.append(RetouchMemoryRecord(
            mode: mode,
            style: recipe.style.rawValue,
            exposure: tuning?.exposure ?? 0,
            subjectEV: subjectEV,
            backgroundEV: backgroundEV,
            warmth: tuning?.warmth ?? 0,
            contrast: tuning?.contrast ?? 0,
            intensity: (recipe.strength * 100).rounded() / 100,
            timestamp: Date().timeIntervalSince1970))
    }

    func stopPreviewWork() {
        renderTask?.cancel()
        cancelAI()
    }

    private func cancelAI() {
        aiTask?.cancel()
        aiTask = nil
        aiRequestID = nil
        isTuning = false
    }

    private func queuePreview() {
        guard let prepared else { return }
        pendingRecipe = recipe.hasEffect ? recipe : nil
        guard pendingRecipe != nil, renderTask == nil else { return }
        let loadID = generation
        renderTask = Task { [weak self, engine] in
            // Only the newest pending recipe is rendered after the current frame.
            while let self, self.generation == loadID, !Task.isCancelled, let job = self.pendingRecipe {
                self.pendingRecipe = nil
                do {
                    let image = try await engine.renderPreview(prepared, recipe: job)
                    guard self.generation == loadID, !Task.isCancelled else { break }
                    if self.recipe.style == job.style && self.recipe.tuning == job.tuning {
                        self.edited = UIImage(cgImage: image)
                    }
                } catch {
                    if self.generation == loadID, !Task.isCancelled, self.recipe == job {
                        self.message = error.localizedDescription
                    }
                }
            }
            if let self, self.generation == loadID { self.renderTask = nil }
        }
    }
}
