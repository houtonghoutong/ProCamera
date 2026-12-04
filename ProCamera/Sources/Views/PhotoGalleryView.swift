import Photos
import SwiftUI
import UIKit

struct PhotoGalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Binding var capturedPhotos: [CapturedPhoto]

    @State private var access = PHAuthorizationStatus.notDetermined
    @State private var recentPhotos: [CapturedPhoto] = []
    @State private var selection: String?
    @State private var deleteTarget: CapturedPhoto?
    @State private var showDeleteConfirmation = false
    @State private var shareFile: TemporaryPhotoFile?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var isComparing = false
    @State private var retouchTab: RetouchTab = .style
    @StateObject private var retouch = RetouchSession()

    private enum RetouchTab: String, CaseIterable {
        case style, fineTune
        var title: String { self == .style ? "风格" : "微调" }
    }

    private var canRead: Bool { access == .authorized || access == .limited }
    private var photos: [CapturedPhoto] { capturedPhotos.isEmpty ? recentPhotos : capturedPhotos }
    private var selectedPhoto: CapturedPhoto? { photos.first { $0.id == selection } }
    private var editAssetID: String? { canRead ? selection : nil }
    private var retouchMatchesSelection: Bool { editAssetID != nil && retouch.assetID == editAssetID }
    private var isBusy: Bool { isWorking || retouch.isSaving }

    var body: some View {
        VStack(spacing: 10) {
            if let selection, let index = photos.firstIndex(where: { $0.id == selection }) {
                HStack(spacing: 10) {
                    Text("\(index + 1) / \(photos.count)")
                        .accessibilityLabel("第 \(index + 1) 张，共 \(photos.count) 张")
                    if retouchMatchesSelection, let format = retouch.sourceFormat {
                        Text("原片 \(format)")
                    }
                    if retouchMatchesSelection, retouch.recipe.hasEffect, let edge = retouch.previewLongEdge {
                        Text("预览 \(edge) px")
                    }
                    if editAssetID != nil {
                        Spacer(minLength: 4)
                        ShootingModeSwitch(mode: Binding(get: { retouch.mode }, set: retouch.setMode),
                                           isEnabled: retouchMatchesSelection && !isBusy && !retouch.isTuning)
                            .accessibilityHint("AI 智能调参会按所选场景参考对应的审美偏好和修图记忆")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, editAssetID != nil ? 16 : 0)
            }
            aiSummary

            if photos.isEmpty {
                if access == .notDetermined {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(canRead ? "暂无照片" : "需要照片访问权限",
                                           systemImage: canRead ? "photo" : "photo.badge.exclamationmark",
                                           description: Text(canRead ? "拍摄一张照片后即可回看。" : "可在系统设置中允许 ProCamera 查看照片。"))
                }
            } else {
                pages
                if !canRead {
                    Text("允许照片访问后可查看原图、精修、分享和删除。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }

            if editAssetID != nil { retouchControls }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            if isWorking { ProgressView().controlSize(.small) }
            toolbar
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await refresh(requestAccess: true) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refresh(requestAccess: false) } }
        }
        .task(id: editAssetID) { [editAssetID] in
            await retouch.load(assetID: editAssetID, asset: editAssetID.flatMap(galleryAsset(for:)))
        }
        .onDisappear { retouch.stopPreviewWork() }
        .onChange(of: selection) { _, _ in
            isComparing = false
            errorMessage = nil
        }
        .onChange(of: retouch.recipe.hasEffect) { _, hasEffect in
            if !hasEffect { isComparing = false }
        }
        .onChange(of: retouch.isTuning) { _, tuning in
            // AI 调参完成后切到微调页，让用户直接看到每个滑块停在哪里。
            guard !tuning, retouch.recipe.aiReason != nil else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { retouchTab = .fineTune }
        }
        .confirmationDialog("删除这张原图？", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            if let deleteTarget {
                Button("从系统相册删除", role: .destructive) { delete(deleteTarget) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该照片也会从 ProCamera 的回看列表移除。")
        }
        .sheet(item: $shareFile) { file in
            PhotoShareSheet(url: file.url)
        }
    }

    private var pages: some View {
        TabView(selection: $selection) {
            ForEach(photos) { photo in
                let isSelected = selection == photo.id
                let hasProxy = isSelected && retouch.assetID == photo.id && retouch.original != nil
                let wantsOriginal = isSelected && !retouch.recipe.hasEffect
                let useProxy = hasProxy && !wantsOriginal
                GalleryPhotoPage(photo: photo, shouldLoad: canRead && isSelected && !useProxy,
                                 fullResolution: wantsOriginal,
                                 displayOverride: useProxy ? retouchedDisplayImage : nil,
                                 onCompare: useProxy && retouch.recipe.hasEffect ? { isComparing = $0 } : nil)
                    .tag(Optional(photo.id))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .allowsHitTesting(!isBusy)
        .overlay(alignment: .topLeading) {
            if isComparing {
                Text("原图")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }

    private var retouchedDisplayImage: UIImage? {
        isComparing || !retouch.recipe.hasEffect ? retouch.original : (retouch.edited ?? retouch.original)
    }

    /// AI 调参的思路说明。参数本身已经填进微调滑块，这里只留一行文字。
    @ViewBuilder
    private var aiSummary: some View {
        if retouchMatchesSelection, let reason = retouch.recipe.aiReason {
            HStack(spacing: 6) {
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
                Spacer(minLength: 4)
                Button("还原", action: retouch.resetToDefaults)
                    .font(.caption.weight(.semibold))
                    .tint(.yellow)
                    .disabled(isBusy)
                    .accessibilityHint("恢复默认风格和强度，并清空全部微调")
            }
            .padding(.horizontal, 16)
        }
    }

    private var retouchControls: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(RetouchStyle.allCases, id: \.self) { style in
                        styleButton(style)
                    }
                    Button(action: retouch.requestAI) {
                        Label("AI 智能调参", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!retouchMatchesSelection || !retouch.canEdit || retouch.isTuning || isBusy)
                    .opacity(retouch.canEdit && !retouch.isTuning ? 1 : 0.58)
                    .accessibilityHint("点击后将压缩图发送到已配置的模型，返回的参数会填进微调滑块")
                }
                .padding(.horizontal, 16)
            }

            retouchTabSwitch

            if retouchTab == .style {
                strengthRow
            } else {
                FineTunePanel(parameters: retouch.availableParameters,
                              adjustments: retouch.adjustments,
                              touched: retouch.touched,
                              isEnabled: retouchMatchesSelection && retouch.canEdit && !isBusy,
                              onChange: retouch.setAdjustment,
                              onReset: retouch.resetAdjustment,
                              onResetAll: retouch.resetAdjustments)
                if let hint = lockedParametersHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            retouchStatus
            Button {
                guard retouchMatchesSelection else { return }
                isComparing = false
                Task { await retouch.save() }
            } label: {
                Label("保存精修图", systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundStyle(.black)
            .disabled(!retouchMatchesSelection || !retouch.canSave || isBusy)
            .padding(.horizontal, 16)
        }
    }

    /// `风格 | 微调` 切换。微调页签上的数字是当前非零参数的个数。
    private var retouchTabSwitch: some View {
        HStack(spacing: 2) {
            ForEach(RetouchTab.allCases, id: \.self) { tab in
                let selected = retouchTab == tab
                Button {
                    guard !selected else { return }
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { retouchTab = tab }
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.title)
                        if tab == .fineTune, !retouch.adjustments.isNeutral {
                            Text("\(retouch.adjustments.nonZero.count)")
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.black.opacity(0.18), in: Capsule())
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(selected ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 30)
                    .background(selected ? Color.yellow : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("精修面板")
    }

    private var strengthRow: some View {
        HStack(spacing: 12) {
            Text("强度").font(.caption.weight(.semibold))
            Slider(value: Binding(get: { retouch.recipe.strength }, set: retouch.setStrength), in: 0...1)
                .tint(.yellow)
                .accessibilityLabel("精修强度")
                .accessibilityValue("\(Int((retouch.recipe.strength * 100).rounded()))%")
                .disabled(!retouchMatchesSelection || !retouch.canEdit || retouch.recipe.style == .original || isBusy)
            Text("\(Int((retouch.recipe.strength * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 38, alignment: .trailing)
        }
        .padding(.horizontal, 16)
    }

    /// 说明哪些参数因为画面或格式原因没有解锁。
    private var lockedParametersHint: String? {
        guard retouchMatchesSelection, retouch.canEdit else { return nil }
        var parts: [String] = []
        if !retouch.hasPortrait { parts.append("未识别到人像") }
        if !retouch.isRAW { parts.append("非 ProRAW") }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "、") + "，对应的专属参数未解锁"
    }

    private func styleButton(_ style: RetouchStyle) -> some View {
        let selected = retouch.recipe.style == style
        return Button(action: { retouch.select(style) }) {
            Text(style.title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .foregroundStyle(selected ? .black : .white)
                .background(selected ? Color.yellow : .white.opacity(0.13), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!retouchMatchesSelection || isBusy)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var retouchStatus: some View {
        if !retouchMatchesSelection {
            ProgressView("准备精修预览").controlSize(.small).font(.caption)
        } else if retouch.isPreparing || retouch.isTuning || retouch.isSaving {
            let status = retouch.isPreparing ? "准备精修预览" : (retouch.isTuning ? "AI 调参中" : "正在用原图生成精修图")
            ProgressView(status).controlSize(.small).font(.caption)
        } else if let file = retouch.savedFile {
            VStack(spacing: 5) {
                Label("已保存精修图（原图已保留）", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
                Button("分享精修图") { shareFile = file }
                    .font(.caption.weight(.semibold))
            }
        } else if let message = retouch.message {
            Text(message).font(.caption).foregroundStyle(.red)
                .multilineTextAlignment(.center).padding(.horizontal, 16)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            Button(action: { dismiss() }) { toolbarLabel("关闭", icon: "xmark") }
                .disabled(isBusy)
            Button(action: share) { toolbarLabel("系统分享", icon: "square.and.arrow.up") }
                .disabled(!canRead || selectedPhoto == nil || isBusy)
                .accessibilityHint("分享原始照片")
            Button(role: .destructive) {
                deleteTarget = selectedPhoto
                showDeleteConfirmation = deleteTarget != nil
            } label: {
                toolbarLabel("删除", icon: "trash")
            }
            .disabled(!canRead || selectedPhoto == nil || isBusy)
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
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
    }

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
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.deleteAssets([asset] as NSArray)
                }
                capturedPhotos.removeAll { $0.id == photo.id }
                recentPhotos.removeAll { $0.id == photo.id }
                selection = photos.isEmpty ? nil : photos[min(index, photos.count - 1)].id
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
    let onCompare: ((Bool) -> Void)?

    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var requestToken: UUID?
    @State private var loadFailed = false

    var body: some View {
        ZStack {
            if let displayImage = displayOverride ?? image ?? photo.thumbnail.map({ UIImage(cgImage: $0) }) {
                ZoomablePhoto(image: displayImage, onCompare: onCompare)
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
        options.resizeMode = fullResolution ? .none : .exact
        options.isNetworkAccessAllowed = true
        let token = UUID()
        requestToken = token
        let scale = min(1, RetouchEngine.previewLongEdge / CGFloat(max(1, max(asset.pixelWidth, asset.pixelHeight))))
        let proxySize = CGSize(width: Double(asset.pixelWidth) * scale, height: Double(asset.pixelHeight) * scale)
        request = PHImageManager.default().requestImage(for: asset,
                                                       targetSize: fullResolution ? PHImageManagerMaximumSize : proxySize,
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

private struct ZoomablePhoto: UIViewRepresentable {
    let image: UIImage
    let onCompare: ((Bool) -> Void)?

    func makeUIView(context: Context) -> PhotoZoomScrollView { PhotoZoomScrollView() }

    func updateUIView(_ view: PhotoZoomScrollView, context: Context) {
        view.display(image)
        view.onCompare = onCompare
    }
}

private final class PhotoZoomScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var fittedViewport = CGSize.zero
    private lazy var compareGesture = UILongPressGestureRecognizer(target: self, action: #selector(compare(_:)))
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
        addGestureRecognizer(compareGesture)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "成片"
        imageView.accessibilityTraits = .image
    }

    required init?(coder: NSCoder) { nil }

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
        case .began: onCompare?(true)
        case .ended, .cancelled, .failed: onCompare?(false)
        default: break
        }
    }
}
