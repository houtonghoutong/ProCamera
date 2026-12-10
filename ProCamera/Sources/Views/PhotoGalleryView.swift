import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhotoGalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Binding var capturedPhotos: [CapturedPhoto]

    @State private var access = PHAuthorizationStatus.notDetermined
    @State private var recentPhotos: [CapturedPhoto] = []
    @State private var selection: String?
    @State private var shareFile: TemporaryPhotoFile?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @StateObject private var compare = CompareController()
    @State private var stage: Stage = .viewing
    @State private var retouchTab: RetouchTab = .smart
    @State private var fineTuneSelection: RetouchParameter?
    @State private var showDiscardConfirmation = false
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @StateObject private var retouch = RetouchSession()
    @ObservedObject private var memory = RetouchMemoryStore.shared

    /// 纯净看图态只展示照片；专注精修态才出现修图控件。
    private enum Stage {
        case viewing, editing
    }

    private enum RetouchTab: String, CaseIterable {
        case smart, fineTune, recipes

        var title: String {
            switch self {
            case .smart: return "智能"
            case .fineTune: return "微调"
            case .recipes: return "配方"
            }
        }

        var icon: String {
            switch self {
            case .smart: return "sparkles"
            case .fineTune: return "slider.horizontal.3"
            case .recipes: return "list.bullet.rectangle"
            }
        }
    }

    private var canRead: Bool { access == .authorized || access == .limited }
    private var photos: [CapturedPhoto] { capturedPhotos.isEmpty ? recentPhotos : capturedPhotos }
    private var selectedPhoto: CapturedPhoto? { photos.first { $0.id == selection } }
    private var editAssetID: String? { canRead ? selection : nil }
    private var retouchMatchesSelection: Bool { editAssetID != nil && retouch.assetID == editAssetID }
    private var isBusy: Bool { isWorking || retouch.isSaving }
    private var panelEnabled: Bool { retouchMatchesSelection && retouch.canEdit && !isBusy }
    /// 选中照片的精修代理图已经准备好。
    private var hasProxy: Bool { retouchMatchesSelection && retouch.original != nil }
    /// 精修预览就绪且不在保存中：右下角按钮和照片长按两个对比入口都可用。
    private var canCompare: Bool { hasProxy && !isBusy }

    var body: some View {
        VStack(spacing: 10) {
            if stage == .viewing {
                viewingHeader
                    .transition(.opacity)
            } else {
                editingNav
                    .transition(.opacity)
            }

            if photos.isEmpty {
                if access == .notDetermined {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(canRead ? "暂无照片" : "需要照片访问权限",
                                           systemImage: canRead ? "photo" : "photo.badge.exclamationmark",
                                           description: Text(canRead ? "拍摄一张照片后即可回看。" : "可在系统设置中允许 ProCamera 查看照片。"))
                }
            } else {
                photoArea
                if !canRead {
                    Text("允许照片访问后可查看原图、精修、分享和删除。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }

            if stage == .editing, editAssetID != nil {
                retouchControls
                    .transition(.opacity)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            if stage == .viewing {
                viewingToolbar
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) { toastView }
        .task {
            // 永远从纯净看图态开始：只有用户自己点「精修」才进入专注精修态。
            stage = .viewing
            await refresh(requestAccess: true)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh(requestAccess: false) } }
        }
        .task(id: editAssetID) { [editAssetID] in
            await retouch.load(assetID: editAssetID, asset: editAssetID.flatMap(galleryAsset(for:)))
        }
        .onDisappear {
            retouch.stopPreviewWork()
            toastTask?.cancel()
        }
        .onChange(of: selection) { _, _ in
            compare.cancel()
            errorMessage = nil
            fineTuneSelection = nil
        }
        .onChange(of: retouch.recipe.hasEffect) { _, hasEffect in
            if !hasEffect { compare.cancel() }
        }
        .onChange(of: retouch.isTuning) { _, tuning in
            // AI 调参完成后切到微调页，让用户直接看到每个滑块停在哪里。
            guard !tuning, retouch.recipe.aiReason != nil else { return }
            fineTuneSelection = retouch.availableParameters
                .filter { retouch.adjustments[$0] != 0 }
                .max { abs(retouch.adjustments[$0]) < abs(retouch.adjustments[$1]) }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { retouchTab = .fineTune }
        }
        .alert("放弃本次修图修改？", isPresented: $showDiscardConfirmation) {
            Button("保存并退出") { save() }
                .disabled(retouch.isTuning)
            Button("放弃修改", role: .destructive) { discardAndExit() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("只有点「保存」才会生成新照片并让 AI 记住这次偏好。")
        }
        .sheet(item: $shareFile) { file in
            PhotoShareSheet(url: file.url)
        }
    }

    // MARK: - 纯净看图态

    /// 顶部只留一行轻量信息：焦段 · 格式，以及场景标签。
    @ViewBuilder
    private var viewingHeader: some View {
        HStack(spacing: 8) {
            if retouchMatchesSelection, !photoInfo.isEmpty {
                Text(photoInfo)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if retouchMatchesSelection {
                Text(retouch.mode.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.14), in: Capsule())
            }
        }
        .frame(minHeight: 30)
        .padding(.horizontal, 16)
    }

    private var photoInfo: String {
        [selection.flatMap(PhotoModeStore.lens(for:)), retouch.formatLabel]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var photoArea: some View {
        ZStack {
            if stage == .viewing {
                pages
            } else if let selectedPhoto {
                // 精修态不翻页：只展示当前照片，缩放、双击放大和长按对比原图照常可用。
                GalleryPhotoPage(photo: selectedPhoto,
                                 shouldLoad: canRead && !hasProxy,
                                 fullResolution: false,
                                 displayOverride: hasProxy ? retouchedDisplayImage : nil,
                                 original: retouch.original,
                                 edited: retouch.edited,
                                 compare: compare,
                                 placeholder: nil,
                                 onCompare: canCompare ? { compare.set($0) } : nil)
                    .id(selectedPhoto.id)
            } else {
                Color.black
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) { originalBadge }
        .overlay(alignment: .bottomTrailing) { compareButton }
    }

    /// 按住对比期间在画面顶部居中弹出的小胶囊。位置贴着照片的上边缘：
    /// 竖构图时照片顶到预览区顶部；横构图时上下留黑，标签仍然落在照片上。
    @ViewBuilder
    private var originalBadge: some View {
        GeometryReader { proxy in
            if stage == .editing, compare.isComparing {
                Text("原图")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.62), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                    .position(x: proxy.size.width / 2, y: originalBadgeCenterY(in: proxy.size))
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(response: 0.2, dampingFraction: 0.78), value: compare.isComparing)
        .allowsHitTesting(false)
    }

    private func originalBadgeCenterY(in size: CGSize) -> CGFloat {
        let inset: CGFloat = 10
        let halfHeight: CGFloat = 12
        guard let image = retouch.original, image.size.width > 0, image.size.height > 0 else {
            return inset + halfHeight
        }
        let fit = min(size.width / image.size.width, size.height / image.size.height)
        let top = (size.height - image.size.height * fit) / 2
        return max(0, top) + inset + halfHeight
    }

    /// 独立对比入口：按住立刻切到原图，松手切回精修效果。
    /// 按下 / 松手只是把已缓存的两张图对调，不调用 RetouchSession，所以不触发渲染，也不进撤销栈。
    @ViewBuilder
    private var compareButton: some View {
        if stage == .editing, hasProxy {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().strokeBorder(.white.opacity(compare.isComparing ? 0.5 : 0.18), lineWidth: 0.5))
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(compare.isComparing ? 1 : 0.88))
            }
            .frame(width: 44, height: 44)
            .scaleEffect(compare.isComparing ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: compare.isComparing)
            .overlay { PressHoldButton(isEnabled: canCompare) { compare.set($0) } }
            .opacity(canCompare ? 1 : 0.4)
            .padding(12)
        }
    }

    private var pages: some View {
        // ProRAW 的解码很重，看图态只取 2048 px 的预览；其余格式取长边 4096 px 的高清图。
        let selectedIsRAW = selection.map(isRAWAsset) ?? false
        return TabView(selection: $selection) {
            ForEach(photos) { photo in
                let isSelected = selection == photo.id
                GalleryPhotoPage(photo: photo,
                                 shouldLoad: canRead && isSelected,
                                 fullResolution: !selectedIsRAW,
                                 displayOverride: nil,
                                 original: nil,
                                 edited: nil,
                                 compare: nil,
                                 placeholder: isSelected && hasProxy ? retouch.original : nil,
                                 onCompare: nil)
                    .tag(Optional(photo.id))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .allowsHitTesting(!isBusy)
    }

    private var retouchedDisplayImage: UIImage? {
        compare.isComparing || !retouch.recipe.hasEffect ? retouch.original : (retouch.edited ?? retouch.original)
    }

    private var viewingToolbar: some View {
        HStack(spacing: 8) {
            Button(action: enterEditing) {
                VStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.title3.weight(.semibold))
                    Text("精修").font(.caption.weight(.semibold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(Color.yellow, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canRead || selectedPhoto == nil || isBusy)
            .accessibilityHint("进入精修：AI 智能调参、参数微调和配方")

            Button(action: share) { toolbarLabel("分享", icon: "square.and.arrow.up") }
                .disabled(!canRead || selectedPhoto == nil || isBusy)
                .accessibilityHint("分享当前照片")
            // 不再弹 App 自己的确认框：直接交给系统相册，由 iOS 弹出唯一一次原生确认。
            Button(role: .destructive, action: deleteSelected) { toolbarLabel("删除", icon: "trash") }
                .disabled(!canRead || selectedPhoto == nil || isBusy)
            Button { dismiss() } label: { toolbarLabel("关闭", icon: "xmark") }
                .disabled(isBusy)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
    }

    private func toolbarLabel(_ title: String, icon: String) -> some View {
        Label {
            Text(title).font(.caption)
        } icon: {
            Image(systemName: icon).font(.title3)
        }
        .labelStyle(GalleryToolbarLabelStyle())
        .frame(maxWidth: .infinity, minHeight: 56)
        .contentShape(Rectangle())
    }

    private func enterEditing() {
        guard canRead, selectedPhoto != nil else { return }
        errorMessage = nil
        retouchTab = .smart
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { stage = .editing }
    }

    // MARK: - 专注精修态

    private var editingNav: some View {
        HStack(spacing: 6) {
            Button("取消", action: requestCancel)
                .font(.subheadline)
                .foregroundStyle(.white)
                .buttonStyle(.plain)
                .frame(minHeight: 36)
            Spacer(minLength: 4)
            navAction("撤销", icon: "arrow.uturn.backward", isEnabled: retouch.canUndo, action: retouch.undo)
            navAction("重做", icon: "arrow.uturn.forward", isEnabled: retouch.canRedo, action: retouch.redo)
            navAction("重置", icon: "arrow.counterclockwise",
                      isEnabled: retouch.canEdit && retouch.recipe != RetouchRecipe.original,
                      action: retouch.resetToOriginal)
            Spacer(minLength: 4)
            Button("保存", action: save)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundStyle(.black)
                .disabled(!retouch.canSave || isBusy)
        }
        .padding(.horizontal, 16)
    }

    private func navAction(_ title: String, icon: String, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(minHeight: 36)
                .background(.white.opacity(0.10), in: Capsule())
                .opacity(isEnabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private var retouchControls: some View {
        VStack(spacing: 8) {
            retouchTabSwitch
            // 三层页签共用一块高度相近的区域，切换时照片不会明显上下跳。
            switch retouchTab {
            case .smart:
                smartPanel.frame(minHeight: 232, alignment: .top)
            case .fineTune:
                fineTunePanel.frame(minHeight: 232, alignment: .top)
            case .recipes:
                RecipeLibraryView(records: Array(memory.records.reversed()), isEnabled: panelEnabled,
                                  onApply: retouch.apply, onDelete: memory.remove)
                    .frame(height: 232)
            }
            retouchStatus
        }
    }

    /// `智能 | 微调 | 配方` 三段式页签。微调上的数字是当前非零参数的个数。
    private var retouchTabSwitch: some View {
        HStack(spacing: 2) {
            ForEach(RetouchTab.allCases, id: \.self) { tab in
                let selected = retouchTab == tab
                Button {
                    guard !selected else { return }
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { retouchTab = tab }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.icon)
                        Text(tab.title)
                        if tab == .fineTune, retouch.activeAdjustmentCount > 0 {
                            Text("\(retouch.activeAdjustmentCount)")
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.black.opacity(0.18), in: Capsule())
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? .black : .white.opacity(0.85))
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(selected ? Color.yellow : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("精修面板")
    }

    // MARK: Tab 1 智能

    private var smartPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                aiButton
                if let previous = memory.latest(for: retouch.mode) {
                    Button { retouch.apply(previous) } label: {
                        Label("套用上一张", systemImage: "clock.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!panelEnabled)
                    .accessibilityHint("套用最近一次保存的配方")
                }
            }
            .padding(.horizontal, 16)

            if let reason = retouch.recipe.aiReason { aiReasonRow(reason) }

            HStack(spacing: 7) {
                ForEach(RetouchStyle.allCases, id: \.self) { style in
                    styleButton(style)
                }
            }
            .padding(.horizontal, 16)

            strengthRow
            modeRow
        }
    }

    private var aiButton: some View {
        Button(action: retouch.requestAI) {
            HStack(spacing: 6) {
                if retouch.isTuning {
                    ProgressView().tint(.black)
                    Text("AI 调参中")
                } else {
                    Image(systemName: "sparkles")
                    Text("AI 智能调参")
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.yellow, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!panelEnabled)
        .opacity(panelEnabled || retouch.isTuning ? 1 : 0.5)
        .accessibilityHint("点击后将压缩图发送到已配置的模型，返回的参数会填进微调滑块")
    }

    /// AI 调参的思路说明。参数本身已经填进微调滑块，这里只留一行文字。
    private func aiReasonRow(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "sparkles")
                .font(.caption)
                .foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                Text("AI：\(reason)")
                    .font(.caption)
                    .foregroundStyle(.primary)
                if let summary = retouch.aiContextSummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    private func styleButton(_ style: RetouchStyle) -> some View {
        let selected = retouch.recipe.style == style
        return Button { retouch.select(style) } label: {
            Text(style.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? .black : .white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Color.yellow : .white.opacity(0.13), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!panelEnabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var strengthRow: some View {
        HStack(spacing: 12) {
            Text("强度").font(.caption.weight(.semibold))
            Slider(value: Binding(get: { retouch.recipe.strength }, set: retouch.setStrength), in: 0...1) { editing in
                editing ? retouch.beginEditing() : retouch.endEditing()
            }
            .tint(.yellow)
            .accessibilityLabel("风格强度")
            .accessibilityValue("\(Int((retouch.recipe.strength * 100).rounded()))%")
            .disabled(!panelEnabled || retouch.recipe.style == .original)
            Text("\(Int((retouch.recipe.strength * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 38, alignment: .trailing)
        }
        .padding(.horizontal, 16)
    }

    private var modeRow: some View {
        HStack(spacing: 10) {
            Text("场景")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ShootingModeSwitch(mode: Binding(get: { retouch.mode }, set: retouch.setMode),
                               isEnabled: panelEnabled)
                .layoutPriority(1)
                .accessibilityHint("AI 智能调参会按所选场景参考对应的审美偏好和修图记忆")
            Spacer(minLength: 0)
            Text("AI 按场景参考偏好")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
    }

    // MARK: Tab 2 微调

    private var fineTunePanel: some View {
        VStack(spacing: 6) {
            FineTunePanel(parameters: retouch.availableParameters,
                          adjustments: retouch.adjustments,
                          touched: retouch.touched,
                          isEnabled: panelEnabled,
                          templates: RetouchTemplate.templates(for: retouch.mode),
                          selection: $fineTuneSelection,
                          onApplyTemplate: applyTemplate,
                          onChange: retouch.setAdjustment,
                          onNudge: retouch.nudge,
                          onEditingChanged: { $0 ? retouch.beginEditing() : retouch.endEditing() },
                          onReset: retouch.resetAdjustment,
                          onResetAll: retouch.resetAdjustments)
            if let hint = lockedParametersHint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 点快捷模板后把刻度尺定位到改动最大的参数，让这次变化一眼可见。
    private func applyTemplate(_ template: RetouchTemplate) {
        guard let changed = retouch.apply(template) else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { fineTuneSelection = changed }
    }

    /// 说明哪些参数因为画面或格式原因没有解锁。
    private var lockedParametersHint: String? {
        guard retouchMatchesSelection, retouch.canEdit else { return nil }
        var parts: [String] = []
        if retouch.mode == .food { parts.append("美食模式跳过人像蒙版") }
        else if !retouch.hasPortrait { parts.append("未识别到人像") }
        if !retouch.isRAW { parts.append("非 ProRAW") }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "、") + "，对应的专属参数未解锁"
    }

    /// 状态行固定占位，出现和消失都不会让下面的布局跳动。
    @ViewBuilder
    private var retouchStatus: some View {
        ZStack {
            if !retouchMatchesSelection || retouch.isPreparing || retouch.isTuning || retouch.isSaving {
                let status = !retouchMatchesSelection || retouch.isPreparing
                    ? "准备精修预览" : (retouch.isTuning ? "AI 调参中" : "正在用原图生成精修图")
                ProgressView(status).controlSize(.small).font(.caption)
            } else if let message = retouch.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
            }
        }
        .frame(height: 18)
    }

    // MARK: 取消 / 保存

    private func requestCancel() {
        guard !isBusy else { return }
        if retouch.hasUnsavedChanges {
            showDiscardConfirmation = true
        } else {
            exitEditing()
        }
    }

    private func exitEditing() {
        // 离开精修态就不再需要预览渲染和进行中的 AI 请求。
        retouch.stopPreviewWork()
        compare.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { stage = .viewing }
    }

    private func discardAndExit() {
        retouch.discardChanges()
        exitEditing()
    }

    private func save() {
        guard retouchMatchesSelection, retouch.canSave, !isBusy else { return }
        compare.cancel()
        Task { await performSave() }
    }

    private func performSave() async {
        guard let newID = await retouch.save() else { return }
        let thumbnail = (retouch.edited ?? retouch.original).flatMap { Self.thumbnail(from: $0) }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            if capturedPhotos.isEmpty {
                // 回看列表来自相册最近 24 张时，重新拉一次，新成片自然排在最后。
                loadRecentPhotos()
                if !recentPhotos.contains(where: { $0.id == newID }) {
                    recentPhotos.append(CapturedPhoto(id: newID, thumbnail: thumbnail))
                }
            } else {
                capturedPhotos.append(CapturedPhoto(id: newID, thumbnail: thumbnail))
            }
            selection = newID
            stage = .viewing
        }
        showToast("✅ 已存为新照片 · AI 已记住本次偏好")
    }

    private static func thumbnail(from image: UIImage, maxPixel: CGFloat = 240) -> CGImage? {
        let side = max(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let scale = min(1, maxPixel / side)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    // MARK: - 提示

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.green, in: Capsule())
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// 顶部弹出绿色胶囊，停留 2 秒后收起。
    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { toast = text }
        UIAccessibility.post(notification: .announcement, argument: text)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { toast = nil }
        }
    }

    // MARK: - 相册

    private func refresh(requestAccess: Bool) async {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined && requestAccess {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        access = status
        if canRead && capturedPhotos.isEmpty { loadRecentPhotos() }
        if selectedPhoto == nil { selection = photos.last?.id }
    }

    private func loadRecentPhotos() {
        let options = PHFetchOptions()
        options.fetchLimit = 24
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        recentPhotos = (0..<assets.count).reversed().map {
            CapturedPhoto(id: assets.object(at: $0).localIdentifier, thumbnail: nil)
        }
    }

    private func share() {
        guard let selectedPhoto, let asset = galleryAsset(for: selectedPhoto.id) else {
            errorMessage = "这张照片无法访问。"
            return
        }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                shareFile = try await TemporaryPhotoFile.original(from: asset)
            } catch {
                errorMessage = "无法分享：\(error.localizedDescription)"
            }
        }
    }

    private func deleteSelected() {
        guard let selectedPhoto else { return }
        delete(selectedPhoto)
    }

    private func delete(_ photo: CapturedPhoto) {
        guard let asset = galleryAsset(for: photo.id) else {
            errorMessage = "这张照片已无法访问。"
            return
        }
        let index = photos.firstIndex { $0.id == photo.id } ?? 0
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                // 这里会触发 iOS 的原生删除确认；用户取消时 performChanges 抛出 userCancelled。
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.deleteAssets([asset] as NSArray)
                }
                withAnimation(.easeInOut(duration: 0.25)) {
                    capturedPhotos.removeAll { $0.id == photo.id }
                    recentPhotos.removeAll { $0.id == photo.id }
                    // 本次拍的照片都删完了：改为展示相册里最近的照片，不会突然变成「暂无照片」。
                    if capturedPhotos.isEmpty && recentPhotos.isEmpty { loadRecentPhotos() }
                    // 删除后停在原来位置上的那张（也就是下一张）；删的是最后一张就停在前一张。
                    selection = photos.isEmpty ? nil : photos[min(index, photos.count - 1)].id
                }
            } catch {
                if (error as? PHPhotosError)?.code != .userCancelled {
                    errorMessage = "无法删除：\(error.localizedDescription)"
                }
            }
        }
    }
}

private func galleryAsset(for id: String) -> PHAsset? {
    PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
}

/// 照片源文件是否为 RAW（ProRAW 的 DNG）。只看文件类型，不解码。
private func isRAWAsset(_ id: String) -> Bool {
    guard let asset = galleryAsset(for: id),
          let identifier = PHAssetResource.assetResources(for: asset)
              .first(where: { $0.type == .photo })?.uniformTypeIdentifier,
          let type = UTType(identifier) else { return false }
    return type.conforms(to: .rawImage)
}

private struct GalleryToolbarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 5) {
            configuration.icon
            configuration.title
        }
    }
}

private struct PhotoShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct GalleryPhotoPage: View {
    let photo: CapturedPhoto
    let shouldLoad: Bool
    let fullResolution: Bool
    let displayOverride: UIImage?
    /// 按住对比时直接换上的两张缓存图，以及负责换图的控制器。
    let original: UIImage?
    let edited: UIImage?
    let compare: CompareController?
    /// 原图还在加载时先显示的预览图，避免切回看图态时黑一下。
    let placeholder: UIImage?
    let onCompare: ((Bool) -> Void)?

    /// 看图态高清图的长边上限。
    private static let viewingLongEdge: CGFloat = 4096

    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var requestToken: UUID?
    @State private var loadFailed = false

    var body: some View {
        ZStack {
            if let displayImage = displayOverride ?? image ?? placeholder ?? photo.thumbnail.map({ UIImage(cgImage: $0) }) {
                ZoomablePhoto(image: displayImage, original: original, edited: edited, compare: compare,
                              onCompare: onCompare)
            } else if loadFailed {
                Text("无法读取这张照片").foregroundStyle(.secondary)
            } else if shouldLoad {
                ProgressView()
            } else {
                Color.black
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if shouldLoad { loadPhoto() } }
        .onChange(of: shouldLoad) { _, load in
            if load { loadPhoto() } else { cancelRequest() }
        }
        .onChange(of: fullResolution) { _, _ in
            guard shouldLoad else { return }
            cancelRequest()
            loadPhoto()
        }
        .onDisappear { cancelRequest() }
    }

    private func loadPhoto() {
        guard requestToken == nil else { return }
        loadFailed = false
        guard let asset = galleryAsset(for: photo.id) else {
            loadFailed = true
            return
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.version = .original
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        let token = UUID()
        requestToken = token
        // 48MP 原图完整解码要占将近 200 MB 内存，翻几张就可能被系统杀掉。
        // 长边 4096 px 在 5 倍放大下依然清晰，内存只有原来的四分之一。
        let longEdge = fullResolution ? Self.viewingLongEdge : RetouchEngine.previewLongEdge
        let scale = min(1, longEdge / CGFloat(max(1, max(asset.pixelWidth, asset.pixelHeight))))
        let targetSize = CGSize(width: (Double(asset.pixelWidth) * scale).rounded(),
                                height: (Double(asset.pixelHeight) * scale).rounded())
        request = PHImageManager.default().requestImage(for: asset,
                                                       targetSize: targetSize,
                                                       contentMode: .aspectFit,
                                                       options: options) { image, info in
            let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            DispatchQueue.main.async {
                guard requestToken == token, !isDegraded else { return }
                self.image = image
                loadFailed = image == nil
                request = nil
            }
        }
    }

    private func cancelRequest() {
        requestToken = nil
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        image = nil
    }
}

/// 「按住对比原图」的唯一状态入口。右下角按钮和照片长按都走这里：
/// 先在触摸事件里把缓存图换好（同步，不等 SwiftUI 的更新周期），再发布状态，让「原图」标签和按钮外观跟上。
@MainActor
private final class CompareController: ObservableObject {
    @Published private(set) var isComparing = false
    /// 当前精修预览的滚动视图，由 `ZoomablePhoto` 在更新时登记。
    weak var scrollView: PhotoZoomScrollView?

    func set(_ comparing: Bool) {
        scrollView?.showOriginal(comparing)
        guard isComparing != comparing else { return }
        isComparing = comparing
    }

    /// 不是按住触发的取消（换照片、离开精修、保存、画面回到原图）：只需要收起标签。
    func cancel() {
        guard isComparing else { return }
        isComparing = false
    }
}

/// 按住期间持续回调的圆形按钮触摸层：按下立刻回调 true，松手或被系统手势打断时回调 false。
/// 用 UIKit 的触摸事件而不是 SwiftUI 手势：没有长按识别延迟，按下和松手都在同一帧内生效。
private struct PressHoldButton: UIViewRepresentable {
    let isEnabled: Bool
    let onPress: (Bool) -> Void

    func makeUIView(context: Context) -> PressHoldView {
        let view = PressHoldView()
        view.onPress = onPress
        view.isUserInteractionEnabled = isEnabled
        return view
    }

    func updateUIView(_ view: PressHoldView, context: Context) {
        view.onPress = onPress
        view.isUserInteractionEnabled = isEnabled
    }
}

private final class PressHoldView: UIView {
    var onPress: ((Bool) -> Void)?
    private var isHolding = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "对比原图"
        accessibilityHint = "按住查看原图，松手恢复精修效果"
    }

    required init?(coder: NSCoder) { nil }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !isHolding else { return }
        isHolding = true
        onPress?(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { release() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { release() }

    private func release() {
        guard isHolding else { return }
        isHolding = false
        onPress?(false)
    }
}

private struct ZoomablePhoto: UIViewRepresentable {
    let image: UIImage
    let original: UIImage?
    let edited: UIImage?
    let compare: CompareController?
    let onCompare: ((Bool) -> Void)?

    func makeUIView(context: Context) -> PhotoZoomScrollView { PhotoZoomScrollView() }

    func updateUIView(_ view: PhotoZoomScrollView, context: Context) {
        view.original = original
        view.edited = edited
        view.display(image)
        view.onCompare = onCompare
        compare?.scrollView = view
    }
}

private final class PhotoZoomScrollView: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let imageView = UIImageView()
    private var fittedViewport = CGSize.zero
    private lazy var compareGesture = UILongPressGestureRecognizer(target: self, action: #selector(compare(_:)))
    /// 长按对比是否由这个视图触发；另一处入口是右下角按钮，两者共用同一个状态。
    private var isComparing = false
    /// 按住对比时直接换上的两张缓存图：原图代理图和当前精修结果。
    var original: UIImage?
    var edited: UIImage?
    var onCompare: ((Bool) -> Void)? {
        didSet { compareGesture.isEnabled = onCompare != nil }
    }

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 5
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        panGestureRecognizer.isEnabled = false
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(zoomAtTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        compareGesture.minimumPressDuration = 0.23
        compareGesture.allowableMovement = 12
        compareGesture.cancelsTouchesInView = false
        compareGesture.isEnabled = false
        compareGesture.delegate = self
        addGestureRecognizer(compareGesture)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "成片"
        imageView.accessibilityTraits = .image
    }

    required init?(coder: NSCoder) { nil }

    /// 按住对比：直接换上另一张缓存图。调用方在触摸事件里同步调用，不经过 SwiftUI 的更新周期。
    func showOriginal(_ show: Bool) {
        guard let target = show ? original : (edited ?? original) else { return }
        display(target)
    }

    func display(_ image: UIImage) {
        guard imageView.image !== image else { return }
        let oldSize = imageView.image?.size
        imageView.image = image
        if let oldSize, oldSize.height > 0, image.size.height > 0,
           abs(oldSize.width / oldSize.height - image.size.width / image.size.height) < 0.002 { return }
        fittedViewport = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != fittedViewport, bounds.width > 0, bounds.height > 0,
              let size = imageView.image?.size, size.width > 0, size.height > 0 else { return }
        fittedViewport = bounds.size
        setZoomScale(1, animated: false)
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: size.width * fit, height: size.height * fit))
        contentSize = imageView.frame.size
        centerImage()
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        // 长按已经生效之后又开始了双指缩放：立刻回到精修效果。
        endCompare()
    }

    /// 只有单指长按才触发对比：两根手指同时落在画面上，或双指缩放已经在进行时都不触发，
    /// 避免捏合缩放时误切到原图。
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === compareGesture else { return true }
        if gestureRecognizer.numberOfTouches > 1 { return false }
        if let pinch = pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed { return false }
        return true
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
        let canPan = zoomScale > minimumZoomScale + 0.01
        if panGestureRecognizer.isEnabled != canPan { panGestureRecognizer.isEnabled = canPan }
    }

    private func centerImage() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func zoomAtTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let point = gesture.location(in: imageView)
        let scale: CGFloat = 2.5
        let width = bounds.width / scale
        let height = bounds.height / scale
        zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
    }

    @objc private func compare(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            isComparing = true
            onCompare?(true)
        case .ended, .cancelled, .failed:
            endCompare()
        default: break
        }
    }

    private func endCompare() {
        guard isComparing else { return }
        isComparing = false
        onCompare?(false)
    }
}
