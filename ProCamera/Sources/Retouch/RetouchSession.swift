import Photos
import SwiftUI
import UniformTypeIdentifiers
import os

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
    /// 撤销栈里的一份完整状态：基础风格、强度、全部微调参数，以及哪些参数被动过。
    struct Snapshot: Equatable {
        var recipe: RetouchRecipe
        var touched: Set<RetouchParameter>
    }

    /// 最多可撤销的步数。
    static let undoLimit = 20

    @Published private(set) var assetID: String?
    @Published private(set) var recipe = RetouchRecipe.original
    @Published private(set) var original: UIImage?
    @Published private(set) var edited: UIImage?
    @Published private(set) var isPreparing = false
    @Published private(set) var isTuning = false
    @Published private(set) var isSaving = false
    @Published private(set) var message: String?
    /// 当前照片的场景模式：优先使用拍摄时记录的标签，否则按是否识别到人物推断，可在精修页手动切换。
    @Published private(set) var mode: ShootingMode = .portrait
    /// 最近一次 AI 调参实际参考了哪些个性化信息，用于界面说明。
    @Published private(set) var aiContextSummary: String?
    /// 被 AI 或用户改动过的参数，滚轮上用小圆点标记。
    @Published private(set) var touched: Set<RetouchParameter> = []
    /// 照片源是否为 ProRAW（DNG），决定是否解锁 RAW 专属参数。
    @Published private(set) var isRAW = false
    /// 撤销 / 重做栈：每一步都是一份完整快照，最新的在末尾。
    @Published private(set) var undoStack: [Snapshot] = []
    @Published private(set) var redoStack: [Snapshot] = []

    private let engine = RetouchEngine()
    private var source: TemporaryPhotoFile?
    private var prepared: RetouchPreview?
    private var generation = UUID()
    private var pendingRecipe: RetouchRecipe?
    private var renderTask: Task<Void, Never>?
    private var aiTask: Task<Void, Never>?
    private var aiRequestID: UUID?
    private var modeIsKnown = false
    /// 刻度尺或强度滑块开始拖动时的状态，松手时才决定要不要入栈。
    private var editBaseline: Snapshot?

    var canEdit: Bool { prepared != nil && !isSaving && !isTuning }
    /// 画面是否已经偏离原图。只有这个状态下「保存」才可用、点「取消」才需要确认。
    var hasUnsavedChanges: Bool { recipe.hasEffect }
    var canSave: Bool { canEdit && hasUnsavedChanges }
    var canUndo: Bool { canEdit && !undoStack.isEmpty }
    var canRedo: Bool { canEdit && !redoStack.isEmpty }
    var hasPortrait: Bool { prepared?.mask != nil }
    var sourceFormat: String? { prepared?.sourceFormat }
    /// 回看页顶部的格式标签：ProRAW 统一显示 RAW，其余显示实际格式。
    var formatLabel: String? { isRAW ? "RAW" : prepared?.sourceFormat }
    var previewLongEdge: Int? { prepared.map { max($0.original.width, $0.original.height) } }
    var adjustments: RetouchAdjustments { recipe.adjustments }
    /// 当前这张照片上真正生效的非零参数个数（不适用于当前场景的参数不计入）。
    var activeAdjustmentCount: Int { availableParameters.filter { recipe.adjustments[$0] != 0 }.count }

    private var snapshot: Snapshot { Snapshot(recipe: recipe, touched: touched) }

    /// 当前照片可用的微调参数：通用参数 + 识别到人像时的人像局部 + ProRAW 的 RAW 专属。
    var availableParameters: [RetouchParameter] {
        RetouchParameter.allCases.filter(isAvailable)
    }

    func isAvailable(_ parameter: RetouchParameter) -> Bool {
        if parameter.requiresPortrait { return hasPortrait }
        if parameter.requiresRAW { return isRAW }
        return true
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
        recipe = RetouchRecipe.original
        touched = []
        undoStack = []
        redoStack = []
        editBaseline = nil
        source = nil
        prepared = nil
        original = nil
        edited = nil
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
            // 左右快速翻看时不为每一张都复制原图、做人像分割：停留片刻才开始准备精修预览。
            try await Task.sleep(for: .milliseconds(300))
            let file = try await TemporaryPhotoFile.original(from: asset)
            // 美食照片强制跳过人像分割，保证食物纹理锐利清晰。
            let preview = try await engine.prepare(source: file.url, detectsPerson: storedMode != .food)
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

    // MARK: - 撤销 / 重做

    /// 一步离散操作（换风格、套模板、套配方、归零、重置）之前调用：把当前状态压入撤销栈。
    private func commit() {
        flushEdit()
        push(snapshot)
    }

    private func push(_ state: Snapshot) {
        undoStack.append(state)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
        redoStack.removeAll()
    }

    /// 手势进行中不入栈；松手时数值确实变了才记一步。
    private func flushEdit() {
        guard let start = editBaseline else { return }
        editBaseline = nil
        if start != snapshot { push(start) }
    }

    private func restore(_ state: Snapshot) {
        recipe = state.recipe
        touched = state.touched
        edited = nil
        message = nil
        queuePreview()
    }

    /// 开始拖动刻度尺或强度滑块。
    func beginEditing() {
        guard canEdit else { return }
        // 上一次手势如果被打断、没有收到结束回调，先把它的结果记下来。
        flushEdit()
        editBaseline = snapshot
    }

    /// 松开刻度尺或强度滑块。
    func endEditing() { flushEdit() }

    func undo() {
        guard canEdit, let previous = undoStack.popLast() else { return }
        redoStack.append(snapshot)
        restore(previous)
    }

    func redo() {
        guard canEdit, let next = redoStack.popLast() else { return }
        undoStack.append(snapshot)
        restore(next)
    }

    // MARK: - 调整

    /// 切换基础风格。微调参数叠加在风格之上，切换风格时保留。
    func select(_ style: RetouchStyle) {
        guard canEdit, recipe.style != style else { return }
        commit()
        recipe.style = style
        edited = nil
        message = nil
        queuePreview()
    }

    func setStrength(_ strength: Double) {
        guard canEdit else { return }
        let clamped = min(1, max(0, strength))
        guard recipe.strength != clamped else { return }
        recipe.strength = clamped
        queuePreview()
    }

    /// 拖动刻度尺时逐帧调用：写入单项参数并触发实时预览。
    func setAdjustment(_ parameter: RetouchParameter, _ value: Double) {
        guard canEdit else { return }
        let clamped = parameter.clamped(value)
        guard recipe.adjustments[parameter] != clamped else { return }
        write(parameter, clamped)
    }

    /// 辅助功能里的逐格调整：每一步都单独入栈。
    func nudge(_ parameter: RetouchParameter, by delta: Double) {
        guard canEdit else { return }
        let value = parameter.clamped(recipe.adjustments[parameter] + delta)
        guard value != recipe.adjustments[parameter] else { return }
        commit()
        write(parameter, value)
    }

    private func write(_ parameter: RetouchParameter, _ value: Double) {
        recipe.adjustments[parameter] = value
        if value == 0 { touched.remove(parameter) } else { touched.insert(parameter) }
        queuePreview()
    }

    /// 双击参数图标：单项归零。
    func resetAdjustment(_ parameter: RetouchParameter) {
        guard canEdit, recipe.adjustments[parameter] != 0 else { return }
        commit()
        write(parameter, 0)
    }

    /// 清空全部微调，保留当前风格。
    func resetAdjustments() {
        guard canEdit, !recipe.adjustments.isNeutral else { return }
        commit()
        recipe.adjustments.reset()
        recipe.aiReason = nil
        touched = []
        queuePreview()
    }

    /// 重置：一键恢复原图。这一步可以撤销。
    func resetToOriginal() {
        guard canEdit, recipe != RetouchRecipe.original || !touched.isEmpty else { return }
        commit()
        restore(Snapshot(recipe: RetouchRecipe.original, touched: []))
    }

    /// 放弃本次修改：回到原图，并清空撤销栈。
    func discardChanges() {
        cancelAI()
        editBaseline = nil
        restore(Snapshot(recipe: RetouchRecipe.original, touched: []))
        undoStack = []
        redoStack = []
    }

    /// 点快捷模板：在当前数值上叠加模板的增量。返回改动最大的参数，方便把刻度尺定位过去。
    @discardableResult
    func apply(_ template: RetouchTemplate) -> RetouchParameter? {
        guard canEdit else { return nil }
        var next = recipe.adjustments
        var changed: [RetouchParameter: Double] = [:]
        for (parameter, delta) in template.adjustments where isAvailable(parameter) {
            let value = RetouchSafety.clamp(parameter, next[parameter] + delta)
            guard value != next[parameter] else { continue }
            next[parameter] = value
            changed[parameter] = value
        }
        guard !changed.isEmpty else { return nil }
        commit()
        recipe.adjustments = next
        for (parameter, value) in changed {
            if value == 0 { touched.remove(parameter) } else { touched.insert(parameter) }
        }
        queuePreview()
        return changed.max { abs($0.value) < abs($1.value) }?.key
    }

    /// 套用一条历史配方：基础风格、强度和全部参数一起落到当前照片上，不适用的参数自动跳过。
    /// 人像局部调光按安全边界收紧（预设不产生假 HDR 感），想更重可以再手动拖滑块。
    func apply(_ record: RetouchMemoryRecord) {
        guard canEdit else { return }
        var adjustments = RetouchAdjustments()
        for (key, value) in record.adjustments {
            guard let parameter = RetouchParameter(rawValue: key), isAvailable(parameter) else { continue }
            adjustments[parameter] = RetouchSafety.clamp(parameter, value)
        }
        let next = RetouchRecipe(style: RetouchStyle(rawValue: record.style) ?? .original,
                                 strength: record.intensity, adjustments: adjustments)
        guard next != recipe else { return }
        commit()
        recipe = next
        touched = Set(adjustments.nonZero.keys)
        edited = nil
        message = nil
        queuePreview()
    }

    /// 手动切换人像 / 风景 / 美食标签，并记住该照片的选择，方便对历史照片生效。
    func setMode(_ newMode: ShootingMode) {
        modeIsKnown = true
        guard mode != newMode else { return }
        mode = newMode
        if let assetID { PhotoModeStore.set(newMode, for: assetID) }
        updateMaskForMode()
    }

    /// 美食模式强制跳过人像蒙版；切回人像 / 风景时再补一次分割。只重做蒙版，不重新解码。
    private func updateMaskForMode() {
        guard let prepared else { return }
        let detectsPerson = mode != .food
        guard prepared.detectsPerson != detectsPerson else { return }
        let loadID = generation
        Task { [weak self, engine] in
            do {
                let updated = try await engine.remask(prepared, detectsPerson: detectsPerson)
                // 连续切换时，较早的那次结果可能后到：只接受与当前模式一致的结果。
                guard let self, self.generation == loadID, !Task.isCancelled,
                      updated.detectsPerson == (self.mode != .food) else { return }
                self.prepared = updated
                self.edited = nil
                self.queuePreview()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == loadID else { return }
                self.message = error.localizedDescription
            }
        }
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
        // 先把旧的风格叠加层和微调清掉，AI 的结果永远落在原图上，
        // 不会叠在已有的重度滤镜上导致色彩溢出。这一步记入撤销栈，失败时原样还回。
        let before = snapshot
        let redoBefore = redoStack
        commit()
        recipe = RetouchRecipe.original
        touched = []
        edited = nil
        queuePreview()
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
                self.recipe = RetouchRecipe(style: tuning.style, strength: RetouchRecipe.defaultStrength,
                                            adjustments: RetouchSafety.clampAI(adjustments),
                                            aiReason: tuning.reason)
                self.touched = Set(self.recipe.adjustments.nonZero.keys)
                self.edited = nil
                self.queuePreview()
            } catch {
                guard let self, self.aiRequestID == requestID, !Task.isCancelled else { return }
                // 网络或解析失败：把点击前的状态原样还回去，不让一次失败吃掉用户已有的修改。
                if self.undoStack.last == before { self.undoStack.removeLast() }
                self.redoStack = redoBefore
                self.restore(before)
                self.message = "AI 调参失败：\(error.localizedDescription)"
            }
        }
    }

    /// 只有这里会导出满血分辨率新图并写入记忆库。成功时返回新照片在相册里的标识。
    @discardableResult
    func save() async -> String? {
        guard canSave, let source, let prepared else { return nil }
        cancelAI()
        let recipe = recipe
        isSaving = true
        message = nil
        defer { isSaving = false }
        do {
            let file = try TemporaryPhotoFile(filename: "ProCamera-精修.heic")
            try await engine.export(source: source.url, destination: file.url, prepared: prepared, recipe: recipe)
            let createdID = OSAllocatedUnfairLock(initialState: Optional<String>.none)
            try await PHPhotoLibrary.shared().performChanges {
                // 创建请求必须在 performChanges 的闭包里创建，放在外面会触发 Photos 的断言并崩溃。
                let creation = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.heic.identifier
                creation.addResource(with: .photo, fileURL: file.url, options: options)
                createdID.withLock { $0 = creation.placeholderForCreatedAsset?.localIdentifier }
            }
            guard let identifier = createdID.withLock({ $0 }) else { throw RetouchError.exportFailed }
            remember(recipe: recipe, isRAW: prepared.isRAW)
            // 成片沿用原片的场景标签和焦段，回看时显示同样的信息。
            PhotoModeStore.set(mode, for: identifier, lens: assetID.flatMap(PhotoModeStore.lens(for:)))
            return identifier
        } catch {
            message = "保存精修图失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 保存即学习：把这张成片最终保留的全部非零微调参数记入本地记忆库。
    /// 当前场景下不生效的参数（例如美食照片上的人像局部）不记进去。
    private func remember(recipe: RetouchRecipe, isRAW: Bool) {
        RetouchMemoryStore.shared.append(RetouchMemoryRecord(
            mode: mode,
            isRAW: isRAW,
            style: recipe.style.rawValue,
            adjustments: Dictionary(uniqueKeysWithValues: recipe.adjustments.nonZero.filter { isAvailable($0.key) }),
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
