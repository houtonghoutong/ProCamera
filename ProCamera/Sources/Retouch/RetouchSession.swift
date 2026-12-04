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
    /// 被 AI 或用户改动过的参数，滚轮上用小圆点标记。
    @Published private(set) var touched: Set<RetouchParameter> = []
    /// 照片源是否为 ProRAW（DNG），决定是否解锁 RAW 专属参数。
    @Published private(set) var isRAW = false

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
    var adjustments: RetouchAdjustments { recipe.adjustments }

    /// 当前照片可用的微调参数：通用参数 + 识别到人像时的人像局部 + ProRAW 的 RAW 专属。
    var availableParameters: [RetouchParameter] {
        RetouchParameter.allCases.filter { parameter in
            if parameter.requiresPortrait { return hasPortrait }
            if parameter.requiresRAW { return isRAW }
            return true
        }
    }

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
        touched = []
        source = nil
        prepared = nil
        original = nil
        edited = nil
        savedFile = nil
        message = nil
        aiContextSummary = nil
        isRAW = false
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
            isRAW = preview.isRAW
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

    /// 切换基础风格。微调参数叠加在风格之上，切换风格时保留。
    func select(_ style: RetouchStyle) {
        guard !isSaving, recipe.style != style else { return }
        cancelAI()
        recipe.style = style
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

    /// 拖动刻度尺时逐帧调用：写入单项参数并触发实时预览。
    func setAdjustment(_ parameter: RetouchParameter, _ value: Double) {
        guard canEdit else { return }
        let clamped = parameter.clamped(value)
        guard recipe.adjustments[parameter] != clamped else { return }
        recipe.adjustments[parameter] = clamped
        if clamped == 0 { touched.remove(parameter) } else { touched.insert(parameter) }
        savedFile = nil
        queuePreview()
    }

    /// 双击参数图标：单项归零。
    func resetAdjustment(_ parameter: RetouchParameter) {
        guard canEdit, recipe.adjustments[parameter] != 0 else { return }
        recipe.adjustments[parameter] = 0
        touched.remove(parameter)
        savedFile = nil
        queuePreview()
    }

    /// 清空全部微调，保留当前风格。
    func resetAdjustments() {
        guard canEdit, !recipe.adjustments.isNeutral else { return }
        recipe.adjustments.reset()
        recipe.aiReason = nil
        touched = []
        savedFile = nil
        queuePreview()
    }

    func resetToDefaults() {
        guard canEdit else { return }
        cancelAI()
        recipe = RetouchRecipe()
        touched = []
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
        let context = RetouchAIContext(mode: mode, isRAW: prepared.isRAW,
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
                // AI 的结果直接落进微调滑块，用户可以看见每个数值并在此基础上继续调。
                // 模型可能给出当前照片用不了的参数（没有蒙版时的人像局部、非 RAW 的降噪），直接丢掉。
                var adjustments = tuning.adjustments
                if prepared.mask == nil {
                    adjustments[.subjectEV] = 0
                    adjustments[.backgroundEV] = 0
                }
                if !prepared.isRAW {
                    for parameter in RetouchParameter.allCases where parameter.requiresRAW {
                        adjustments[parameter] = 0
                    }
                }
                self.recipe.style = tuning.style
                self.recipe.adjustments = adjustments
                self.recipe.aiReason = tuning.reason
                self.touched = Set(adjustments.nonZero.keys)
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
            remember(recipe: recipe, isRAW: prepared.isRAW)
        } catch {
            message = "保存精修图失败：\(error.localizedDescription)"
        }
    }

    /// 保存即学习：把这张成片最终保留的全部非零微调参数记入本地记忆库。
    private func remember(recipe: RetouchRecipe, isRAW: Bool) {
        RetouchMemoryStore.shared.append(RetouchMemoryRecord(
            mode: mode,
            isRAW: isRAW,
            style: recipe.style.rawValue,
            adjustments: recipe.adjustments.nonZero,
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
                    // RAW 专属参数变了要先重新解码预览图。
                    var preview = self.prepared ?? prepared
                    if job.adjustments.rawValues != preview.rawAdjustments {
                        preview = try await engine.reprepare(preview, raw: job.adjustments)
                        guard self.generation == loadID, !Task.isCancelled else { break }
                        self.prepared = preview
                    }
                    let image = try await engine.renderPreview(preview, recipe: job)
                    guard self.generation == loadID, !Task.isCancelled else { break }
                    if self.recipe == job {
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
