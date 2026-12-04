import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

struct MagicSelectionPoint: Identifiable, Sendable {
    let id = UUID()
    var location: CGPoint
    var includes: Bool
}

enum MagicSelectionError: LocalizedError {
    case modelMissing, invalidOutput, encodingFailed

    var errorDescription: String? {
        switch self {
        case .modelMissing: String(localized: "The Magic Selection model is unavailable.")
        case .invalidOutput: String(localized: "Magic Selection could not produce a mask.")
        case .encodingFailed: String(localized: "The mask could not be saved.")
        }
    }
}

actor MagicSelectionEngine {
    struct Selection: Sendable {
        let overlay: CGImage
        let backend: MagicSelectionBackend
        let candidate: Int
        let usedFallback: Bool
    }

    private final class SendableModel: @unchecked Sendable {
        let model: MLModel

        init(_ model: MLModel) {
            self.model = model
        }
    }

    private let source: CGImage
    private let context = CIContext(options: [.cacheIntermediates: false])
    private static let logger = Logger(subsystem: "com.guilleme.Lumora", category: "MagicSelection")
    private var usedFallback = false
    private var latestVisionMatte: CIImage?
    private var encoder: SendableModel?
    private var decoder: SendableModel?
    private var embedding: MLMultiArray?
    private var resizedSize = CGSize.zero
    private var latestMask: MLMultiArray?
    private var latestCandidate = 0

    init(source: CGImage) { self.source = source }

    func prepare() async throws {
        #if !targetEnvironment(simulator)
        if #available(iOS 27.0, macOS 27.0, *) { return }
        #endif
        try await prepareMobileSAM()
    }

    private func prepareMobileSAM() async throws {
        let models = try Self.loadModels()
        let input = try prepareInput()
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image_normalized_padded": MLFeatureValue(multiArray: input)
        ])
        let output = try await models.0.model.prediction(from: provider, options: MLPredictionOptions())
        try Task.checkCancellation()
        guard let value = output.featureValue(for: "image_embedding")?.multiArrayValue else {
            throw MagicSelectionError.invalidOutput
        }
        encoder = models.0
        decoder = models.1
        embedding = value
    }

    func select(points: [MagicSelectionPoint]) async throws -> Selection {
        if points.count == 1 {
            // Clearing points starts a fresh selection, with a new chance to use Vision.
            usedFallback = false
            latestVisionMatte = nil
            latestMask = nil
            latestCandidate = 0
        }
        #if !targetEnvironment(simulator)
        if #available(iOS 27.0, macOS 27.0, *), !usedFallback {
            guard let seed = points.first(where: \.includes) else {
                throw MagicSelectionError.invalidOutput
            }
            do {
                let refinements = points.filter { $0.id != seed.id }
                if let mask = try await VisionPointSegmentation.mask(
                    in: source, seed: seed.location, refinements: refinements) {
                    let matte = visionMatte(from: mask)
                    let preview = try makeVisionPreview(matte)
                    latestVisionMatte = matte
                    return Selection(overlay: preview, backend: .vision, candidate: 0, usedFallback: false)
                }
                Self.logger.notice("Using MobileSAM because Vision returned no selection mask.")
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                let failure = error as NSError
                Self.logger.notice("Using MobileSAM after Vision error \(failure.domain, privacy: .public) (\(failure.code)).")
            }
            if decoder == nil { try await prepareMobileSAM() }
            let fallback = try await selectMobileSAM(points: points)
            usedFallback = true
            return Selection(overlay: fallback.overlay, backend: .mobileSAM,
                             candidate: fallback.candidate, usedFallback: true)
        }
        #endif
        return try await selectMobileSAM(points: points)
    }

    private func selectMobileSAM(points: [MagicSelectionPoint]) async throws -> Selection {
        guard let decoder, let embedding else { throw MagicSelectionError.modelMissing }
        let coordinates = try MLMultiArray(shape: [1, 8, 2], dataType: .float32)
        let labels = try MLMultiArray(shape: [1, 8], dataType: .float32)
        // Padded prompts and the unused prior still pass through the model.
        // Fresh MLMultiArray storage can contain NaNs; a zero weight does not
        // make NaN arithmetic safe, so initialize every input explicitly.
        coordinates.dataPointer.assumingMemoryBound(to: Float.self)
            .update(repeating: 0, count: coordinates.count)
        for index in 0..<8 { labels[index] = -1 }
        let scale = 1_024.0 / Double(max(source.width, source.height))
        for (index, point) in points.prefix(8).enumerated() {
            coordinates[index * 2] = NSNumber(value: Float(point.location.x * Double(source.width) * scale))
            coordinates[index * 2 + 1] = NSNumber(value: Float(point.location.y * Double(source.height) * scale))
            labels[index] = NSNumber(value: point.includes ? Float(1) : Float(0))
        }
        let prior = try MLMultiArray(shape: [1, 1, 256, 256], dataType: .float32)
        let hasPrior = try MLMultiArray(shape: [1], dataType: .float32)
        prior.dataPointer.assumingMemoryBound(to: Float.self)
            .update(repeating: 0, count: prior.count)
        // MobileSAM supports iterative refinement through mask_input. Reusing
        // the currently displayed proposal prevents a new positive point from
        // reinterpreting the prompt as a different fragment of the same object.
        // A first point (including the first point after Clear) still starts
        // from an empty mask.
        if points.count > 1, let latestMask {
            for y in 0..<256 {
                for x in 0..<256 {
                    prior[[0, 0, y, x] as [NSNumber]] =
                        latestMask[[0, latestCandidate, y, x] as [NSNumber]]
                }
            }
            hasPrior[0] = 1
        } else {
            hasPrior[0] = 0
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image_embedding": MLFeatureValue(multiArray: embedding),
            "point_coords": MLFeatureValue(multiArray: coordinates),
            "point_labels": MLFeatureValue(multiArray: labels),
            "mask_input": MLFeatureValue(multiArray: prior),
            "has_mask_input": MLFeatureValue(multiArray: hasPrior)
        ])
        let output = try await decoder.model.prediction(from: provider, options: MLPredictionOptions())
        try Task.checkCancellation()
        guard let masks = output.featureValue(for: "low_res_masks")?.multiArrayValue,
              let scores = output.featureValue(for: "quality_scores")?.multiArrayValue else {
            throw MagicSelectionError.invalidOutput
        }
        let candidate = bestCandidate(in: masks, scores: scores, points: points)
        guard let preview = makeMaskImage(masks, candidate: candidate) else {
            throw MagicSelectionError.invalidOutput
        }
        latestMask = masks
        latestCandidate = candidate
        latestVisionMatte = nil
        return Selection(overlay: preview, backend: .mobileSAM, candidate: candidate, usedFallback: usedFallback)
    }

    func selectCandidate(_ index: Int) throws -> CGImage {
        if let latestVisionMatte { return try makeVisionPreview(latestVisionMatte) }
        guard let latestMask else { throw MagicSelectionError.invalidOutput }
        let candidate = min(2, max(0, index))
        latestCandidate = candidate
        guard let preview = makeMaskImage(latestMask, candidate: candidate) else {
            throw MagicSelectionError.invalidOutput
        }
        return preview
    }

    func finalizedMask() throws -> GeneratedMask {
        let matte = latestVisionMatte
            ?? latestMask.flatMap { makeMaskCIImage($0, candidate: latestCandidate) }
        guard let matte else {
            throw MagicSelectionError.invalidOutput
        }
        let output = matte.cropped(to: sourceExtent)
        guard let gray = CGColorSpace(name: CGColorSpace.linearGray),
              let image = context.createCGImage(output, from: sourceExtent, format: .L8, colorSpace: gray)
        else { throw MagicSelectionError.encodingFailed }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { throw MagicSelectionError.encodingFailed }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw MagicSelectionError.encodingFailed }
        return GeneratedMask(kind: .magic, pngData: data as Data,
                             width: image.width, height: image.height,
                             magicSelectionBackend: latestVisionMatte == nil ? .mobileSAM : .vision).validated
    }

    private var sourceExtent: CGRect {
        CGRect(x: 0, y: 0, width: source.width, height: source.height)
    }

    private func visionMatte(from mask: CGImage) -> CIImage {
        // Mask samples are coverage values. Skip color-profile conversion.
        let matte = CIImage(cgImage: mask, options: [.colorSpace: NSNull()])
        return matte.clampedToExtent().transformed(by: CGAffineTransform(
            scaleX: CGFloat(source.width) / CGFloat(mask.width),
            y: CGFloat(source.height) / CGFloat(mask.height)
        )).cropped(to: sourceExtent)
    }

    private func makeVisionPreview(_ matte: CIImage) throws -> CGImage {
        let blend = CIFilter.blendWithMask()
        blend.inputImage = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 132.0 / 255))
            .cropped(to: sourceExtent)
        blend.backgroundImage = CIImage(color: .clear).cropped(to: sourceExtent)
        blend.maskImage = matte
        guard let output = blend.outputImage,
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let image = context.createCGImage(output, from: sourceExtent, format: .RGBA8, colorSpace: color)
        else { throw MagicSelectionError.invalidOutput }
        return image
    }

    private func prepareInput() throws -> MLMultiArray {
        let scale = 1_024.0 / Double(max(source.width, source.height))
        let width = Int(Double(source.width) * scale + 0.5)
        let height = Int(Double(source.height) * scale + 0.5)
        resizedSize = CGSize(width: width, height: height)
        let image = CIImage(cgImage: source).transformed(by: CGAffineTransform(
            scaleX: Double(width) / Double(source.width), y: Double(height) / Double(source.height)))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &rgba, rowBytes: width * 4,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let array = try MLMultiArray(shape: [1, 3, 1024, 1024], dataType: .float32)
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        pointer.initialize(repeating: 0, count: 3 * 1024 * 1024)
        let mean: [Float] = [123.675, 116.28, 103.53]
        let deviation: [Float] = [58.395, 57.12, 57.375]
        for y in 0..<height {
            for x in 0..<width {
                let pixel = (y * width + x) * 4
                let plane = y * 1024 + x
                for channel in 0..<3 {
                    pointer[channel * 1024 * 1024 + plane] =
                        (Float(rgba[pixel + channel]) - mean[channel]) / deviation[channel]
                }
            }
        }
        return array
    }

    private func maskCoverage(_ masks: MLMultiArray, candidate: Int) -> [UInt8]? {
        var logits = [Float](repeating: 0, count: 256 * 256)
        for y in 0..<256 {
            for x in 0..<256 {
                logits[y * 256 + x] = masks[[0, candidate, y, x] as [NSNumber]].floatValue
            }
        }
        // Upsample the padded score field, then crop at the exact content size.
        // Rounding the small crop first also shifts non-square image boundaries.
        return MagicMaskRasterizer.coverage(logits: logits, width: 256, height: 256,
            contentWidth: Double(resizedSize.width) / 4,
            contentHeight: Double(resizedSize.height) / 4,
            outputWidth: source.width, outputHeight: source.height)
    }

    private func makeMaskCIImage(_ masks: MLMultiArray, candidate: Int) -> CIImage? {
        guard let bytes = maskCoverage(masks, candidate: candidate),
              let provider = CGDataProvider(data: Data(bytes) as CFData),
              let gray = CGColorSpace(name: CGColorSpace.linearGray),
              let image = CGImage(width: source.width, height: source.height, bitsPerComponent: 8,
                                  bitsPerPixel: 8, bytesPerRow: source.width, space: gray,
                                  bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return CIImage(cgImage: image)
    }

    private func bestCandidate(in masks: MLMultiArray, scores: MLMultiArray,
                               points: [MagicSelectionPoint]) -> Int {
        let width = max(1, min(256, Int(resizedSize.width / 4 + 0.5)))
        let height = max(1, min(256, Int(resizedSize.height / 4 + 0.5)))
        let pixelCount = width * height
        var candidates: [(index: Int, score: Float, coverage: Double, mismatches: Int)] = []

        for candidate in 0..<3 {
            var selected = 0
            for y in 0..<height {
                for x in 0..<width where masks[[0, candidate, y, x] as [NSNumber]].floatValue > 0 {
                    selected += 1
                }
            }
            var mismatches = 0
            for point in points {
                let x = min(width - 1, max(0, Int(point.location.x * Double(width))))
                let y = min(height - 1, max(0, Int(point.location.y * Double(height))))
                let isSelected = masks[[0, candidate, y, x] as [NSNumber]].floatValue > 0
                if isSelected != point.includes { mismatches += 1 }
            }
            candidates.append((candidate, scores[candidate].floatValue,
                               Double(selected) / Double(pixelCount), mismatches))
        }

        let usable = candidates.filter { $0.coverage > 0.0005 && $0.coverage < 0.95 }
        let pool = usable.isEmpty ? candidates : usable
        let fewestMismatches = pool.map(\.mismatches).min() ?? 0
        let coherent = pool.filter { $0.mismatches == fewestMismatches }
        let largestCoverage = coherent.map(\.coverage).max() ?? 0
        // Start with the broadest coherent proposal. The user can switch to either
        // tighter proposal, or remove an unwanted area with a negative point.
        let broad = coherent.filter { $0.coverage >= largestCoverage - 0.03 }
        let chosen = broad.max { $0.score < $1.score }?.index ?? coherent.first?.index ?? 0
        return chosen
    }

    private func makeMaskImage(_ masks: MLMultiArray, candidate: Int) -> CGImage? {
        guard let coverage = maskCoverage(masks, candidate: candidate) else { return nil }
        let width = source.width, height = source.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for index in coverage.indices {
            // Premultiplied alpha, with exactly the same edge as the saved mask.
            let alpha = UInt8((Int(coverage[index]) * 132 + 127) / 255)
            rgba[index * 4] = alpha
            rgba[index * 4 + 3] = alpha
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: color,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    private static func loadModels() throws -> (SendableModel, SendableModel) {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        func load(_ name: String) throws -> MLModel {
            if let compiled = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return try MLModel(contentsOf: compiled, configuration: configuration)
            }
            if let package = Bundle.main.url(forResource: name, withExtension: "mlpackage", subdirectory: "Models") {
                return try MLModel(contentsOf: MLModel.compileModel(at: package), configuration: configuration)
            }
            throw MagicSelectionError.modelMissing
        }
        return try (SendableModel(load("MobileSAMEncoder")), SendableModel(load("MobileSAMDecoder")))
    }
}
