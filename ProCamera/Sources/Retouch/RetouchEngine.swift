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

struct RetouchTuning: Decodable, Equatable, Sendable {
    let style: RetouchStyle
    let exposure: Double
    let subjectEV: Double
    let backgroundEV: Double
    let warmth: Double
    let contrast: Double
    let reason: String

    private enum CodingKeys: String, CodingKey {
        case style, exposure, warmth, contrast, reason
        case subjectEV = "subject_ev"
        case backgroundEV = "background_ev"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let value = try fields.decode(String.self, forKey: .style)
        guard let style = RetouchStyle(rawValue: value), style != .original else {
            throw DecodingError.dataCorruptedError(forKey: .style, in: fields, debugDescription: "Unknown retouch style")
        }
        self.style = style
        exposure = Self.clamped(try fields.decode(Double.self, forKey: .exposure), to: -0.5...0.5)
        subjectEV = Self.clamped(try fields.decode(Double.self, forKey: .subjectEV), to: 0...0.6)
        backgroundEV = Self.clamped(try fields.decode(Double.self, forKey: .backgroundEV), to: -0.5...0.2)
        warmth = Self.clamped(try fields.decode(Double.self, forKey: .warmth), to: -15...15)
        contrast = Self.clamped(try fields.decode(Double.self, forKey: .contrast), to: -10...15)
        reason = String(try fields.decode(String.self, forKey: .reason)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(15))
    }

    private static func clamped(_ value: Double, to limits: ClosedRange<Double>) -> Double {
        value.isFinite ? min(limits.upperBound, max(limits.lowerBound, value)) : 0
    }
}

struct RetouchRecipe: Equatable, Sendable {
    var style: RetouchStyle = .natural
    var strength: Double = 0.75
    var tuning: RetouchTuning?

    var hasEffect: Bool { style != .original && strength > 0 }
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
}

actor RetouchEngine {
    static let previewLongEdge: CGFloat = 2048
    static let minimumPersonCoverage = 0.02
    private let context: CIContext
    private let workingSpace: CGColorSpace
    private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private struct CachedGrade {
        let previewID: UUID
        let style: RetouchStyle
        let tuning: RetouchTuning?
        let image: CIImage
    }
    private var cachedGrade: CachedGrade?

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

    func prepare(source: URL) throws -> RetouchPreview {
        try Task.checkCancellation()
        cachedGrade = nil
        let decoded = try decode(source, maxDimension: Self.previewLongEdge)
        let proxy = try rasterize(decoded.image, colorSpace: decoded.colorSpace)
        try Task.checkCancellation()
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
        return RetouchPreview(original: proxy, mask: lighting == nil ? nil : mask, lighting: lighting,
                              sourceFormat: decoded.sourceFormat)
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
        let graded: CIImage
        if let cachedGrade, cachedGrade.previewID == prepared.id,
           cachedGrade.style == recipe.style, cachedGrade.tuning == recipe.tuning {
            graded = cachedGrade.image
        } else {
            let graph = gradeImage(original, prepared: prepared, recipe: recipe)
            // Reuse the completed grade while dragging; only the final blend changes per frame.
            let cached = context.createCGImage(graph, from: original.extent, format: .RGBAh, colorSpace: workingSpace)
            graded = cached.map { CIImage(cgImage: $0) } ?? graph
            cachedGrade = CachedGrade(previewID: prepared.id, style: recipe.style, tuning: recipe.tuning, image: graded)
        }
        let image = mix(graded, with: original, strength: recipe.strength)
        return try rasterize(image, colorSpace: prepared.original.colorSpace ?? displayP3)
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

    func export(source: URL, destination: URL, prepared: RetouchPreview, recipe: RetouchRecipe) throws {
        try Task.checkCancellation()
        let decoded = try decode(source, maxDimension: nil)
        let upright = recipe.hasEffect
            ? mix(gradeImage(decoded.image, prepared: prepared, recipe: recipe), with: decoded.image,
                  strength: recipe.strength)
            : decoded.image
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
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: orientation]
        ]
        if var exif = decoded.exif {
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
        let exif: [CFString: Any]?
        let sourceFormat: String?
    }

    private func decode(_ url: URL, maxDimension: CGFloat?) throws -> DecodedImage {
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
            guard let raw = CIRAWFilter(imageURL: url) else { throw RetouchError.unreadableImage }
            orientation = taggedOrientation ?? raw.orientation
            raw.orientation = .up
            if raw.isLuminanceNoiseReductionSupported {
                raw.luminanceNoiseReductionAmount = min(0.24, raw.luminanceNoiseReductionAmount)
            }
            if raw.isSharpnessSupported { raw.sharpnessAmount = min(0.30, max(0.18, raw.sharpnessAmount)) }
            if let maxDimension {
                let longEdge = max(raw.nativeSize.width, raw.nativeSize.height)
                let decodeLimit = maxDimension * 1.25
                if longEdge > decodeLimit { raw.scaleFactor = Float(decodeLimit / longEdge) }
            }
            guard let result = raw.outputImage else { throw RetouchError.unreadableImage }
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
                            exif: properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
                            sourceFormat: sourceFormat)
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

    private func gradeImage(_ original: CIImage, prepared: RetouchPreview, recipe: RetouchRecipe) -> CIImage {
        let tuning = recipe.tuning
        let global = exposure(original, ev: tuning?.exposure ?? 0)
        let temperature = tuning?.warmth ?? 0
        let contrast = 1 + (tuning?.contrast ?? 0) / 100
        let base = global.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: contrast])
        guard let mask = prepared.mask else {
            return grade(base, style: recipe.style, warmth: temperature, protectedSubject: false)
                .applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 0.94, "inputShadowAmount": recipe.style == .natural ? 0.07 : 0.0
                ]).cropped(to: original.extent)
        }
        let backlight = prepared.lighting?.subjectLift ?? 0
        let subjectEV = tuning?.subjectEV ?? backlight
        let backgroundEV = tuning?.backgroundEV ?? (recipe.style == .cinematic ? -0.15 : 0)
        var backgroundBase = exposure(base, ev: backgroundEV)
        if recipe.style == .cinematic {
            backgroundBase = backgroundBase.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: 0.20, kCIInputRadiusKey: 1.8
            ])
        }
        let background = grade(backgroundBase, style: recipe.style, warmth: temperature, protectedSubject: false)
            .applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": backlight > 0 ? 0.74 : 0.87, "inputShadowAmount": 0.0
            ])
        let subject = grade(exposure(base, ev: subjectEV), style: recipe.style,
                            warmth: temperature * 0.45, protectedSubject: true)
            .applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 0.92, "inputShadowAmount": subjectEV > 0 ? 0.12 : 0.04
            ])
        let radius = max(0.75, max(original.extent.width, original.extent.height) / Self.previewLongEdge * 1.6)
        let feathered = scaledMask(mask, to: original.extent).clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: original.extent)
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
        // Lift the midtones with the requested gain, tapering to zero at display white.
        let gain = pow(2, ev) - 1
        let shoulder = CIVector(x: 0, y: 1 + gain, z: -gain, w: 0)
        return image.applyingFilter("CIColorClamp").applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": shoulder, "inputGreenCoefficients": shoulder, "inputBlueCoefficients": shoulder
        ])
    }

    private func grade(_ image: CIImage, style: RetouchStyle, warmth: Double, protectedSubject: Bool) -> CIImage {
        let offset: Double = style == .film ? 315 : 0
        let tuned = image.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500, y: 0),
            "inputTargetNeutral": CIVector(x: 6500 + warmth * 23 + (protectedSubject ? offset * 0.3 : offset),
                                          y: style == .film && !protectedSubject ? -7 : 0)
        ])
        switch style {
        case .original:
            return image
        case .natural:
            return tuned.applyingFilter("CIVibrance", parameters: [kCIInputAmountKey: protectedSubject ? 0.08 : 0.14])
                .applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: protectedSubject ? 0.07 : 0.14])
        case .film:
            var soft = tuned.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: protectedSubject ? 0.024 : 0.067),
                "inputPoint1": CIVector(x: 0.25, y: protectedSubject ? 0.275 : 0.309),
                "inputPoint2": CIVector(x: 0.5, y: 0.53), "inputPoint3": CIVector(x: 0.75, y: 0.744),
                "inputPoint4": CIVector(x: 1, y: protectedSubject ? 0.965 : 0.92)
            ]).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: protectedSubject ? 0.96 : 0.84])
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
            let shaped = tuned.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: protectedSubject ? 1.025 : 1.08, kCIInputSaturationKey: 0.96
            ])
            guard !protectedSubject else { return shaped }
            return shaped.applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": CIVector(x: 0, y: 0.96, z: 0.063, w: 0),
                "inputBlueCoefficients": CIVector(x: 0.009, y: 1.025, z: -0.053, w: 0)
            ])
        }
    }
}
