import CoreImage
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import Vision

enum RetouchStyle: String, CaseIterable, Sendable {
    case original, natural, film, cinematic

    var title: String {
        switch self {
        case .original: return "原图"
        case .natural: return "自然通透"
        case .film: return "胶片"
        case .cinematic: return "电影感"
        }
    }
}

/// 一张照片当前的精修配方：基础风格（按强度混合）+ 叠加在其上的全参数微调。
struct RetouchRecipe: Equatable, Sendable {
    /// 风格与 AI 调参的默认总强度。75% 时一眼就能看出被修过；35% 只留一点方向感，原片的质感都在。
    static let defaultStrength = 0.35

    var style: RetouchStyle = .natural
    var strength: Double = RetouchRecipe.defaultStrength
    var adjustments = RetouchAdjustments()
    /// 最近一次 AI 调参给出的思路，界面上显示一行说明。
    var aiReason: String?

    /// 什么都没动的原图状态。
    static let original = RetouchRecipe(style: .original)

    var hasEffect: Bool { (style != .original && strength > 0) || !adjustments.isNeutral }
}

enum RetouchError: LocalizedError {
    case originalUnavailable, unreadableImage, renderFailed, exportFailed

    var errorDescription: String? {
        switch self {
        case .originalUnavailable: return "无法读取这张照片的原始文件。"
        case .unreadableImage: return "无法解码这张照片。"
        case .renderFailed: return "精修渲染失败，请重试。"
        case .exportFailed: return "无法生成精修照片。"
        }
    }
}

struct RetouchLighting: Sendable {
    let subject: Double
    let background: Double?

    var subjectLift: Double {
        let backlight = max(0, (background ?? subject) - subject)
        guard subject < 0.23 || (subject < 0.42 && backlight > 0.16) else { return 0 }
        return min(0.5, 0.25 + max(backlight, 0.23 - subject) * 0.55)
    }
}

struct RetouchPreview: Sendable {
    let id = UUID()
    let original: CGImage
    let mask: CIImage?
    let lighting: RetouchLighting?
    var sourceFormat: String? = nil
    var isRAW = false
    /// 生成 `original` 时用到的 RAW 专属参数，用来判断是否需要重新解码。
    var rawAdjustments: [RetouchParameter: Double] = [:]
    var sourceURL: URL? = nil
    /// 这张预览是否做过人像分割。美食模式为 false，强制跳过蒙版。
    var detectsPerson = true
}

actor RetouchEngine {
    static let previewLongEdge: CGFloat = 2048
    static let minimumPersonCoverage = 0.02
    /// 人物蒙版的高斯羽化半径，占画面长边的比例。
    /// 1.5% 的羽化让人物与背景的明暗过渡彻底柔和，不会出现贴纸一样的硬边或白边。
    static let maskFeatherRatio: CGFloat = 0.015
    /// 线性空间的 18% 中灰：曝光读数按这一点标定。
    static let middleGray = 0.18
    private let context: CIContext
    private let workingSpace: CGColorSpace
    private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    /// 风格层只和风格、强度有关，拖动微调滑块时直接复用。
    private struct CachedBase {
        let previewID: UUID
        let style: RetouchStyle
        let strength: Double
        let image: CIImage
    }
    private var cachedBase: CachedBase?

    init() {
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        workingSpace = space
        let options: [CIContextOption: Any] = [.workingColorSpace: space, .cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: options)
        } else {
            context = CIContext(options: options)
        }
    }

    /// 准备一张照片的预览。`detectsPerson` 为 false 时完全跳过人像分割（美食模式）。
    func prepare(source: URL, detectsPerson: Bool = true) throws -> RetouchPreview {
        try Task.checkCancellation()
        cachedBase = nil
        let decoded = try decode(source, maxDimension: Self.previewLongEdge, raw: RetouchAdjustments())
        let proxy = try rasterize(decoded.image, colorSpace: decoded.colorSpace)
        let (mask, lighting) = try personMatte(in: proxy, detectsPerson: detectsPerson)
        return RetouchPreview(original: proxy, mask: mask, lighting: lighting,
                              sourceFormat: decoded.sourceFormat, isRAW: decoded.isRaw,
                              rawAdjustments: [:], sourceURL: source, detectsPerson: detectsPerson)
    }

    /// 只重做人物蒙版和光照测量，不重新解码。精修页切换场景模式时用：
    /// 切到美食强制丢掉蒙版，切回人像 / 风景再补一次分割。
    func remask(_ prepared: RetouchPreview, detectsPerson: Bool) throws -> RetouchPreview {
        try Task.checkCancellation()
        let (mask, lighting) = try personMatte(in: prepared.original, detectsPerson: detectsPerson)
        return RetouchPreview(original: prepared.original, mask: mask, lighting: lighting,
                              sourceFormat: prepared.sourceFormat, isRAW: prepared.isRAW,
                              rawAdjustments: prepared.rawAdjustments, sourceURL: prepared.sourceURL,
                              detectsPerson: detectsPerson)
    }

    private func personMatte(in proxy: CGImage, detectsPerson: Bool) throws -> (mask: CIImage?, lighting: RetouchLighting?) {
        try Task.checkCancellation()
        guard detectsPerson else { return (nil, nil) }
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cgImage: proxy, orientation: .up)
        let mask: CIImage?
        do {
            try handler.perform([request])
            mask = request.results?.first.flatMap { observation in
                let pixels = observation.pixelBuffer
                guard Self.personCoverage(in: pixels) >= Self.minimumPersonCoverage else { return nil }
                return CIImage(cvPixelBuffer: pixels, options: [.colorSpace: NSNull()])
            }
        } catch {
            // The styles still work on the whole image when a device cannot produce a matte.
            mask = nil
        }
        try Task.checkCancellation()
        let lighting = mask.flatMap { measureLighting(in: CIImage(cgImage: proxy), mask: $0) }
        return (lighting == nil ? nil : mask, lighting)
    }

    /// RAW 专属参数（降噪、局部动态范围）只能在解码阶段生效，所以改它们时要重新解码预览图。
    /// 人物蒙版沿用上一次的结果，只重新测量一次光照。
    func reprepare(_ prepared: RetouchPreview, raw: RetouchAdjustments) throws -> RetouchPreview {
        try Task.checkCancellation()
        guard let source = prepared.sourceURL else { return prepared }
        let decoded = try decode(source, maxDimension: Self.previewLongEdge, raw: raw)
        let proxy = try rasterize(decoded.image, colorSpace: decoded.colorSpace)
        try Task.checkCancellation()
        let lighting = prepared.mask.flatMap { measureLighting(in: CIImage(cgImage: proxy), mask: $0) }
        return RetouchPreview(original: proxy, mask: lighting == nil ? nil : prepared.mask, lighting: lighting,
                              sourceFormat: prepared.sourceFormat, isRAW: prepared.isRAW,
                              rawAdjustments: raw.rawValues, sourceURL: source,
                              detectsPerson: prepared.detectsPerson)
    }

    static func personCoverage(in mask: CVPixelBuffer) -> Double {
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return 0 }
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        let width = CVPixelBufferGetWidth(mask)
        let height = CVPixelBufferGetHeight(mask)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(mask) else { return 0 }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(mask)
        var foreground = 0
        for y in 0..<height {
            let row = bytes.advanced(by: y * stride)
            for x in 0..<width where row[x] >= 128 { foreground += 1 }
        }
        return Double(foreground) / Double(width * height)
    }

    func renderPreview(_ prepared: RetouchPreview, recipe: RetouchRecipe) throws -> CGImage {
        try Task.checkCancellation()
        guard recipe.hasEffect else { return prepared.original }
        let original = CIImage(cgImage: prepared.original)
        var image = original
        if recipe.style != .original && recipe.strength > 0 {
            if let cachedBase, cachedBase.previewID == prepared.id,
               cachedBase.style == recipe.style, cachedBase.strength == recipe.strength {
                image = cachedBase.image
            } else {
                let graded = gradeImage(original, prepared: prepared, style: recipe.style)
                let mixed = mix(graded, with: original, strength: recipe.strength)
                // 风格层光栅化一次，之后拖动微调滑块时只重跑微调链路。
                let cached = context.createCGImage(mixed, from: original.extent, format: .RGBAh, colorSpace: workingSpace)
                image = cached.map { CIImage(cgImage: $0) } ?? mixed
                cachedBase = CachedBase(previewID: prepared.id, style: recipe.style,
                                        strength: recipe.strength, image: image)
            }
        }
        let adjusted = apply(recipe.adjustments, to: image, mask: prepared.mask)
        return try rasterize(adjusted, colorSpace: prepared.original.colorSpace ?? displayP3)
    }

    func aiJPEG(_ prepared: RetouchPreview) throws -> Data {
        try Task.checkCancellation()
        let preview = resized(CIImage(cgImage: prepared.original), maxDimension: 768)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = context.jpegRepresentation(of: preview, colorSpace: sRGB,
                                                     options: [quality: 0.6]) else {
            throw RetouchError.renderFailed
        }
        return jpeg
    }

    /// 满分辨率导出：所有微调参数（含 ProRAW 专属参数）都应用到原图，另存为新文件。
    func export(source: URL, destination: URL, prepared: RetouchPreview, recipe: RetouchRecipe) throws {
        try Task.checkCancellation()
        let decoded = try decode(source, maxDimension: nil, raw: recipe.adjustments)
        var upright = decoded.image
        if recipe.style != .original && recipe.strength > 0 {
            upright = mix(gradeImage(upright, prepared: prepared, style: recipe.style), with: upright,
                          strength: recipe.strength)
        }
        if !recipe.adjustments.isNeutral {
            upright = apply(recipe.adjustments, to: upright, mask: prepared.mask)
        }
        let inverse: CGImagePropertyOrientation
        switch decoded.orientation {
        case .left: inverse = .right
        case .right: inverse = .left
        default: inverse = decoded.orientation
        }
        // Render upright for Vision, then restore the stored pixel orientation and original tag.
        let stored = normalized(upright.oriented(inverse))
        guard let pixels = context.createCGImage(stored, from: stored.extent, format: .RGBA8,
                                                 colorSpace: decoded.colorSpace, deferred: true),
              let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.heic.identifier as CFString,
                                                           1, nil) else { throw RetouchError.exportFailed }
        let orientation = decoded.orientation.rawValue
        var metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.96,
            kCGImagePropertyOrientation: orientation
        ]
        // 成片保留原片的拍摄信息：机型与镜头（TIFF / EXIF）、地点（GPS）、版权（IPTC）。
        // 苹果私有的 MakerNote 描述的是原片的 HDR 增益等信息，对新像素不再成立，去掉。
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyExifAuxDictionary] {
            if let value = decoded.properties[key] { metadata[key] = value }
        }
        var tiff = decoded.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation] = orientation
        tiff[kCGImagePropertyTIFFSoftware] = "ProCamera"
        metadata[kCGImagePropertyTIFFDictionary] = tiff
        if var exif = decoded.properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifMakerNote)
            exif[kCGImagePropertyExifPixelXDimension] = pixels.width
            exif[kCGImagePropertyExifPixelYDimension] = pixels.height
            metadata[kCGImagePropertyExifDictionary] = exif
        }
        CGImageDestinationAddImage(output, pixels, metadata as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw RetouchError.exportFailed }
    }

    private struct DecodedImage {
        let image: CIImage
        let colorSpace: CGColorSpace
        let orientation: CGImagePropertyOrientation
        /// 原片主图的全部元数据（EXIF、TIFF、GPS 等）。
        let properties: [CFString: Any]
        let sourceFormat: String?
        let isRaw: Bool
    }

    private func decode(_ url: URL, maxDimension: CGFloat?, raw: RetouchAdjustments) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw RetouchError.unreadableImage }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let taggedOrientation = (properties[kCGImagePropertyOrientation] as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) }
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let image: CIImage
        let colorSpace: CGColorSpace
        let orientation: CGImagePropertyOrientation
        let isDNG = type?.identifier == "com.adobe.raw-image" || url.pathExtension.lowercased() == "dng"
        let isRaw = isDNG || type?.conforms(to: .rawImage) == true

        if isRaw {
            guard let filter = CIRAWFilter(imageURL: url) else { throw RetouchError.unreadableImage }
            orientation = taggedOrientation ?? filter.orientation
            filter.orientation = .up
            // 0 表示沿用文件自带的默认值，1 表示拉到最大。
            if filter.isLuminanceNoiseReductionSupported {
                let base = min(0.24, filter.luminanceNoiseReductionAmount)
                filter.luminanceNoiseReductionAmount = base + Float(raw[.luminanceNR]) * (1 - base)
            }
            if filter.isColorNoiseReductionSupported {
                let base = filter.colorNoiseReductionAmount
                filter.colorNoiseReductionAmount = base + Float(raw[.colorNR]) * (1 - base)
            }
            let boost = Float(raw[.rawBoost])
            if boost > 0 {
                if filter.isLocalToneMapSupported {
                    let base = filter.localToneMapAmount
                    filter.localToneMapAmount = base + boost * (1 - base)
                }
                filter.boostShadowAmount = min(2, filter.boostShadowAmount + boost * 0.6)
            }
            if filter.isSharpnessSupported { filter.sharpnessAmount = min(0.30, max(0.18, filter.sharpnessAmount)) }
            if let maxDimension {
                let longEdge = max(filter.nativeSize.width, filter.nativeSize.height)
                let decodeLimit = maxDimension * 1.25
                if longEdge > decodeLimit { filter.scaleFactor = Float(decodeLimit / longEdge) }
            }
            guard let result = filter.outputImage else { throw RetouchError.unreadableImage }
            image = result
            colorSpace = displayP3
        } else {
            let pixels: CGImage?
            if let maxDimension {
                pixels = CGImageSourceCreateThumbnailAtIndex(source, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension * 1.25),
                    kCGImageSourceCreateThumbnailWithTransform: false
                ] as CFDictionary)
            } else {
                pixels = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary)
            }
            guard let pixels else { throw RetouchError.unreadableImage }
            image = CIImage(cgImage: pixels)
            orientation = taggedOrientation ?? .up
            colorSpace = pixels.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? displayP3
        }

        let upright = normalized(image.oriented(orientation))
        guard !upright.extent.isEmpty, !upright.extent.isInfinite else { throw RetouchError.unreadableImage }
        var result = maxDimension.map { resized(upright, maxDimension: $0) } ?? upright
        if isRaw {
            result = result.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: 0.35
            ]).cropped(to: result.extent)
        }
        let sourceFormat: String?
        if isDNG { sourceFormat = "RAW · DNG" }
        else if isRaw { sourceFormat = "RAW" }
        else if type == .heic || type == .heif { sourceFormat = "HEIF" }
        else if type == .jpeg { sourceFormat = "JPEG" }
        else { sourceFormat = type?.preferredFilenameExtension?.uppercased() }
        return DecodedImage(image: result, colorSpace: colorSpace, orientation: orientation,
                            properties: properties,
                            sourceFormat: sourceFormat, isRaw: isRaw)
    }

    private func rasterize(_ image: CIImage, colorSpace: CGColorSpace) throws -> CGImage {
        guard let pixels = context.createCGImage(image, from: image.extent.integral, format: .RGBA8,
                                                 colorSpace: colorSpace) else { throw RetouchError.renderFailed }
        return pixels
    }

    private func normalized(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    private func resized(_ image: CIImage, maxDimension: CGFloat) -> CIImage {
        let size = image.extent.size
        let scale = min(1, maxDimension / max(size.width, size.height))
        guard scale < 1 else { return image }
        let target = CGRect(x: 0, y: 0, width: max(1, (size.width * scale).rounded()),
                            height: max(1, (size.height * scale).rounded()))
        return image.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0
        ]).cropped(to: target)
    }

    private func scaledMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        normalized(mask).transformed(by: CGAffineTransform(scaleX: extent.width / mask.extent.width,
                                                          y: extent.height / mask.extent.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// 把蒙版放大到画面尺寸并做高斯羽化。半径按画面长边动态适配：
    /// 2048 px 的预览约 31 px，满分辨率导出时等比放大，预览和成片的过渡宽度一致。
    private func featheredMask(_ mask: CIImage, to extent: CGRect) -> CIImage {
        let radius = max(extent.width, extent.height) * Self.maskFeatherRatio
        return scaledMask(mask, to: extent).clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
    }

    private func measureLighting(in photo: CIImage, mask: CIImage) -> RetouchLighting? {
        let small = resized(photo, maxDimension: 256)
        let extent = small.extent
        let matte = scaledMask(mask, to: extent).cropped(to: extent)
        let weights = CIVector(x: 0.229, y: 0.692, z: 0.079, w: 0)
        let luma = small.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": weights, "inputGVector": weights, "inputBVector": weights
        ]).applyingFilter("CIColorClamp")
        let black = CIImage(color: .black).cropped(to: extent)
        let coverage = average(matte)
        guard coverage > 0.008 else { return nil }
        let weighted = average(blend(luma, over: black, using: matte))
        let background = coverage < 0.985 ? min(1, max(0, (average(luma) - weighted) / (1 - coverage))) : nil
        return RetouchLighting(subject: min(1, max(0, weighted / coverage)), background: background)
    }

    private func average(_ image: CIImage) -> Double {
        let average = image.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: image.extent)
        ])
        var rgba = [Float](repeating: 0, count: 4)
        rgba.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            context.render(average, toBitmap: address, rowBytes: bytes.count,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
                           colorSpace: workingSpace)
        }
        return Double(rgba[0])
    }

    // MARK: - 全参数微调

    /// 把微调参数应用到图像上。只执行非零的参数，预览与导出共用同一条链路。
    private func apply(_ a: RetouchAdjustments, to image: CIImage, mask: CIImage?) -> CIImage {
        let extent = image.extent
        let longEdge = max(extent.width, extent.height)
        // 以预览尺寸为 1 的倍率，导出原图时半径类参数按比例放大，保持观感一致。
        let scale = longEdge / Self.previewLongEdge
        var out = image

        // 人像局部：先按蒙版分区调整，再叠加全局参数。
        let subjectEV = a[.subjectEV]
        let backgroundEV = a[.backgroundEV]
        if let mask, subjectEV != 0 || backgroundEV != 0 {
            let feathered = featheredMask(mask, to: extent)
            let subject = exposure(out, ev: subjectEV)
            let background = exposure(out, ev: backgroundEV)
            out = blend(subject, over: background, using: feathered).cropped(to: extent)
        }

        if a[.exposure] != 0 { out = exposure(out, ev: a[.exposure]) }
        if let curve = toneCurve(a) {
            out = out.applyingFilter("CIToneCurve", parameters: curve).cropped(to: extent)
        }
        let warmth = a[.warmth]
        let tint = a[.tint]
        if warmth != 0 || tint != 0 {
            // 目标白点越冷画面越暖，所以正值（更暖 / 偏洋红）要降低目标色温、负向偏移色调。
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 - warmth * 1200, y: -tint * 70)
            ]).cropped(to: extent)
        }
        if a[.vibrance] != 0 {
            out = out.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: a[.vibrance] * 0.9])
        }
        if a[.saturation] != 0 {
            out = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + a[.saturation]])
        }
        if a[.clarity] != 0 {
            // 清晰度是局部反差：在感知空间里做，正负两档都不会改变整体亮度。
            // CIUnsharpMask 不接受负强度，负向改用大半径模糊按比例回混。
            let clarity = a[.clarity]
            let radius = longEdge * 0.011
            let perceptual = out.applyingFilter("CILinearToSRGBToneCurve")
            let detailed: CIImage
            if clarity > 0 {
                detailed = perceptual.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: radius, kCIInputIntensityKey: clarity * 0.9
                ]).cropped(to: extent)
            } else {
                let soft = perceptual.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: extent)
                detailed = soft.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: perceptual, kCIInputTimeKey: 1 + clarity * 0.6
                ]).cropped(to: extent)
            }
            out = detailed.applyingFilter("CISRGBToneCurveToLinear").cropped(to: extent)
        }
        let sharpness = a[.sharpness]
        if sharpness > 0 {
            out = out.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.4 + sharpness * 0.8])
        } else if sharpness < 0 {
            out = out.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: -sharpness * 1.6 * scale])
                .cropped(to: extent)
        }
        if a[.vignette] != 0 { out = vignette(a[.vignette], on: out, extent: extent) }
        if a[.grain] > 0 { out = grain(a[.grain], on: out, extent: extent, scale: scale) }
        return out
    }

    /// 高光、阴影、黑点、对比度合成一条五点曲线（CIToneCurve 在感知空间插值）。
    private func toneCurve(_ a: RetouchAdjustments) -> [String: Any]? {
        let shadows = a[.shadows]
        let highlights = a[.highlights]
        let black = a[.blackPoint]
        let contrast = a[.contrast]
        guard shadows != 0 || highlights != 0 || black != 0 || contrast != 0 else { return nil }
        // 五个控制点依次对应黑场、阴影、中灰、高光、白场。
        // 黑点往右为正：压低黑场和阴影（压实最暗处）；往左为负：提亮黑场（发灰的褪色感）。
        let y0 = -(black >= 0 ? 0.08 : 0.10) * black - 0.04 * contrast
        let y1 = 0.25 - (black >= 0 ? 0.05 : 0.07) * black
            + (shadows >= 0 ? 0.20 : 0.21) * shadows - 0.07 * contrast
        let y2 = 0.5 + 0.05 * shadows
        let y3 = 0.75 + (highlights >= 0 ? 0.20 : 0.32) * highlights + 0.07 * contrast
        let y4 = 1.0 + (highlights >= 0 ? 0.14 : 0.08) * highlights + 0.05 * contrast
        func point(_ x: Double, _ y: Double) -> CIVector { CIVector(x: x, y: min(1.3, max(-0.2, y))) }
        return [
            "inputPoint0": point(0, y0), "inputPoint1": point(0.25, y1), "inputPoint2": point(0.5, y2),
            "inputPoint3": point(0.75, y3), "inputPoint4": point(1, y4)
        ]
    }

    /// 正值压暗四周，负值提亮四周。
    private func vignette(_ amount: Double, on image: CIImage, extent: CGRect) -> CIImage {
        let radius = hypot(extent.width, extent.height) / 2
        let strength = abs(amount) * 0.85
        let edge = amount > 0
            ? CIColor(red: 0, green: 0, blue: 0, alpha: strength)
            : CIColor(red: 1, green: 1, blue: 1, alpha: strength * 0.6)
        guard let gradient = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: extent.midX, y: extent.midY),
            "inputRadius0": radius * 0.45, "inputRadius1": radius,
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            "inputColor1": edge
        ])?.outputImage else { return image }
        return gradient.cropped(to: extent)
            .applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: image])
            .cropped(to: extent)
    }

    /// 0 为无颗粒。颗粒在感知空间里叠加：噪点减去 0.5 后按强度缩放，再与画面做滤色，
    /// 平均亮度不变，暗部颗粒比高光更明显（接近胶片的观感）。
    private func grain(_ amount: Double, on image: CIImage, extent: CGRect, scale: CGFloat) -> CIImage {
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return image }
        // 导出原图时把噪点放大到与预览同样的相对颗粒大小。
        let sized = (scale > 1.01 ? noise.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : noise)
            .cropped(to: extent)
        // 随机噪点的颜色通道和 alpha 互不相关，直接取颜色会被随机透明度带偏。
        // alpha 通道本身就是均匀随机数，用它生成不透明灰度噪点，再轻微模糊，让颗粒更柔和。
        let alphaOnly = CIVector(x: 0, y: 0, z: 0, w: 1)
        let gray = sized.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": alphaOnly, "inputGVector": alphaOnly, "inputBVector": alphaOnly,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ]).clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.7 * scale])
            .cropped(to: extent)
        // 减去 0.5、乘以强度，得到以 0 为中心的增量（三个通道都读灰度的 R）。
        let gain = 0.3 * amount
        let weights = CIVector(x: gain, y: 0, z: 0, w: 0)
        let delta = gray.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": weights, "inputGVector": weights, "inputBVector": weights,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: -0.5 * gain, y: -0.5 * gain, z: -0.5 * gain, w: 1)
        ])
        // 滤色（s + d − s·d）在这里等价于 d + s·(1 − d)：既不会让透明度累加到 2，
        // 又能让正负增量都生效；直接用加法合成会把 alpha 加到 2，后续滤镜按预乘处理时画面会被减半。
        let perceptual = image.applyingFilter("CILinearToSRGBToneCurve")
        let textured = delta.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: perceptual])
            .applyingFilter("CIColorClamp")
            .cropped(to: extent)
        return textured.applyingFilter("CISRGBToneCurveToLinear").cropped(to: extent)
    }

    // MARK: - 基础风格

    private func gradeImage(_ original: CIImage, prepared: RetouchPreview, style: RetouchStyle) -> CIImage {
        guard style != .original else { return original }
        guard let mask = prepared.mask else {
            return grade(original, style: style, protectedSubject: false)
                .applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 0.94, "inputShadowAmount": style == .natural ? 0.07 : 0.0
                ]).cropped(to: original.extent)
        }
        let backlight = prepared.lighting?.subjectLift ?? 0
        var backgroundBase = exposure(original, ev: style == .cinematic ? -0.15 : 0)
        if style == .cinematic {
            backgroundBase = backgroundBase.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: 0.20, kCIInputRadiusKey: 1.8
            ])
        }
        let background = grade(backgroundBase, style: style, protectedSubject: false)
            .applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": backlight > 0 ? 0.74 : 0.87, "inputShadowAmount": 0.0
            ])
        let subject = grade(exposure(original, ev: backlight), style: style, protectedSubject: true)
            .applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 0.92, "inputShadowAmount": backlight > 0 ? 0.12 : 0.04
            ])
        let feathered = featheredMask(mask, to: original.extent)
        return blend(subject, over: background, using: feathered).cropped(to: original.extent)
    }

    private func mix(_ graded: CIImage, with original: CIImage, strength: Double) -> CIImage {
        let amount = min(1, max(0, strength))
        if amount == 1 { return graded }
        return original.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: graded, kCIInputTimeKey: amount
        ]).cropped(to: original.extent)
    }

    private func blend(_ foreground: CIImage, over background: CIImage, using mask: CIImage) -> CIImage {
        foreground.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: mask
        ])
    }

    private func exposure(_ image: CIImage, ev: Double) -> CIImage {
        guard ev != 0 else { return image }
        if ev < 0 { return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]) }
        // 提亮用高光肩部曲线 y = (1+g)x − g·x²：白场固定不动，高光不会被推爆。
        // 增益按 18% 中灰标定（y/x = 1 + g·0.82），保证滑块读数就是中间调实际提亮的 EV。
        let gain = (pow(2, ev) - 1) / (1 - Self.middleGray)
        let shoulder = CIVector(x: 0, y: 1 + gain, z: -gain, w: 0)
        return image.applyingFilter("CIColorClamp").applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": shoulder, "inputGreenCoefficients": shoulder, "inputBlueCoefficients": shoulder
        ])
    }

    private func grade(_ image: CIImage, style: RetouchStyle, protectedSubject: Bool) -> CIImage {
        let offset: Double = style == .film ? 315 : 0
        let tuned = image.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500, y: 0),
            "inputTargetNeutral": CIVector(x: 6500 + (protectedSubject ? offset * 0.3 : offset),
                                          y: style == .film && !protectedSubject ? -7 : 0)
        ])
        switch style {
        case .original:
            return image
        case .natural:
            // 只用温和的自然饱和度和轻微锐化，不动整体反差，肤色保持干净。
            return tuned.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: protectedSubject ? 0.06 : 0.10])
                .applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: protectedSubject ? 0.07 : 0.14])
        case .film:
            // 高光滚落到 0.92 / 0.965，黑场略微抬起；降饱和从 0.84 收到 0.90，画面不发灰。
            var soft = tuned.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: protectedSubject ? 0.024 : 0.067),
                "inputPoint1": CIVector(x: 0.25, y: protectedSubject ? 0.275 : 0.309),
                "inputPoint2": CIVector(x: 0.5, y: 0.53), "inputPoint3": CIVector(x: 0.75, y: 0.744),
                "inputPoint4": CIVector(x: 1, y: protectedSubject ? 0.965 : 0.92)
            ]).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: protectedSubject ? 0.98 : 0.90])
            if !protectedSubject {
                soft = soft.applyingFilter("CIColorPolynomial", parameters: [
                    "inputRedCoefficients": CIVector(x: -0.007, y: 0.976, z: 0.059, w: 0),
                    "inputGreenCoefficients": CIVector(x: 0.009, y: 1.012, z: -0.012, w: 0),
                    "inputBlueCoefficients": CIVector(x: 0.015, y: 1.016, z: -0.075, w: 0)
                ])
            }
            guard !protectedSubject, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return soft }
            let grain = noise.cropped(to: image.extent).applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0.0, kCIInputContrastKey: 0.22
            ])
            return grain.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: soft])
        case .cinematic:
            // 反差增量从 1.08 收到 1.04（人物 1.015），配合 gradeImage 里的高光压缩，暗部和高光都不硬。
            let shaped = tuned.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: protectedSubject ? 1.015 : 1.04, kCIInputSaturationKey: 0.96
            ])
            guard !protectedSubject else { return shaped }
            return shaped.applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": CIVector(x: 0, y: 0.96, z: 0.063, w: 0),
                "inputBlueCoefficients": CIVector(x: 0.009, y: 1.025, z: -0.053, w: 0)
            ])
        }
    }
}
