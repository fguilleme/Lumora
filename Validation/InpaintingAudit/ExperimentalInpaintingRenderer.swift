import CoreImage
import CoreML
import Foundation
@testable import LumoraCore

struct InpaintingOptions: Sendable {
    enum Context: Sendable { case adaptive, wholePhoto }
    var includeShadows = false
    var context: Context = .adaptive
    /// Inference padding in units of a 512-pixel grid, for reproducible comparisons.
    var paddingAt512: CGFloat?
    var refineColors = true
}

enum ExperimentalInpaintingRenderer {
    static func generate(_ input: CIImage, correction: ManualBlemishCorrection, context: CIContext,
                         options: InpaintingOptions = .init(), diagnostics: InpaintingDiagnostics? = nil) throws -> ImageRepair {
        guard InpaintingModelStore.isInstalled else { throw InpaintingError.modelMissing }
        try Task.checkCancellation()
        let load = ContinuousClock.now
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: InpaintingModelStore.modelURL, configuration: configuration)
        diagnostics?.phase("modelLoad", since: load)
        let inputs = model.modelDescription.inputDescriptionsByName
        guard let photo = inputs["image"]?.imageConstraint, photo.pixelFormatType == kCVPixelFormatType_32BGRA,
              let matte = inputs["mask"]?.imageConstraint, matte.pixelFormatType == kCVPixelFormatType_OneComponent8,
              photo.pixelsWide == matte.pixelsWide, photo.pixelsHigh == matte.pixelsHigh,
              photo.pixelsWide == photo.pixelsHigh, photo.pixelsWide > 0 else { throw InpaintingError.invalidModel }
        let w = photo.pixelsWide, h = photo.pixelsHigh
        let grid = CGRect(x: 0, y: 0, width: w, height: h)
        let extent = input.extent
        guard extent.isFiniteRect, extent.width > 0, extent.height > 0 else { throw PhotoError.renderFailed }
        let prepare = ContinuousClock.now
        let selection = try HealingTargetMask.image(correction, extent: extent, hard: true)
        let bounds = HealingTargetMask.bounds(correction, extent: extent)
        guard !bounds.isEmpty else { throw PhotoError.renderFailed }
        let exclusions = try correction.targetStrokes?.contains(where: \.erase) == true
            ? HealingTargetMask.image(correction, extent: extent, hard: true, exclusions: true) : nil
        let shadowStart = ContinuousClock.now
        let shadow = try options.includeShadows && correction.objectMask != nil
            ? InpaintingShadow.propose(in: input, selection: selection, bounds: bounds, context: context,
                                       diagnostics: diagnostics) : nil
        diagnostics?.phase("shadowAnalysis", since: shadowStart)
        diagnostics?.measure("shadowConfidence", shadow?.confidence ?? 0)
        let area = shadow.map { bounds.union($0.bounds) } ?? bounds
        let crop = window(extent: extent, target: area, mode: options.context)
        let black = CIImage(color: .black).cropped(to: grid)
        func resize(_ image: CIImage, extend: Bool = false) -> CIImage {
            (extend ? image.clampedToExtent() : image).cropped(to: crop)
                .transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: .init(scaleX: grid.width / crop.width, y: grid.height / crop.height))
                .cropped(to: grid)
        }
        func binary(_ image: CIImage) -> CIImage {
            image.composited(over: black).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5])
                .cropped(to: grid)
        }
        let selected = binary(resize(selection))
        let shadowGrid = shadow.map { binary(resize($0.matte)) } ?? black
        let guardMask = exclusions.map { binary(resize($0)).applyingFilter("CIColorInvert") }
        func honorExclusions(_ image: CIImage) -> CIImage {
            guard let guardMask else { return image }
            return image.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: guardMask])
                .cropped(to: grid)
        }
        let unit = grid.width / 512
        let combined = selected.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: shadowGrid])
        // A small closing fills pinholes, while retaining intentional openings and manual exclusions.
        let closed = correction.objectMask == nil ? combined : combined.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: unit * 1.25])
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: unit * 1.25])
        let core = honorExclusions(binary(closed.cropped(to: grid)))
        let relativeSize = sqrt((area.width * area.height) / (crop.width * crop.height))
        let paddingAt512 = options.paddingAt512 ?? min(8, max(2, 2 + 9 * relativeSize))
        let grow = core.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [
            kCIInputRadiusKey: unit * max(0, min(paddingAt512, 32))
        ])
        // LaMa interprets every nonzero byte as a hole. Threshold only after all resampling.
        let inferenceMask = honorExclusions(binary(grow.cropped(to: grid)))
        let featherScale = correction.objectMask == nil ? correction.validated.feather / 0.45 : 1
        let edge = min(3 * unit, max(1, paddingAt512 * unit * 0.5 * featherScale))
        let feather = core.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: edge])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: edge * 0.65])
            .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: core])
        let composite = honorExclusions(feather.applyingFilter("CIMinimumCompositing", parameters: [
            kCIInputBackgroundImageKey: inferenceMask
        ]).cropped(to: grid))
        let source = resize(input, extend: true)
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let gray = CGColorSpace(name: CGColorSpace.linearGray) else { throw InpaintingError.invalidModel }
        let imageBuffer = try buffer(source, grid: grid, format: photo.pixelFormatType, colorSpace: sRGB, context: context)
        let maskBuffer = try buffer(inferenceMask, grid: grid, format: matte.pixelFormatType, colorSpace: gray, context: context)
        diagnostics?.phase("preparationIncludingShadowAnalysis", since: prepare)
        diagnostics?.measure("inferenceWidth", Double(w))
        diagnostics?.measure("inferenceHeight", Double(h))
        diagnostics?.measure("sourceCropWidth", crop.width)
        diagnostics?.measure("sourceCropHeight", crop.height)
        diagnostics?.measure("sourcePixelsPerInferencePixel", crop.width / grid.width)
        diagnostics?.measure("paddingAt512", paddingAt512)
        diagnostics?.detail("computeUnitsRequested", "all")
        diagnostics?.image("03-user-selection", selection, context: context, mask: true)
        if let diagnostics, correction.objectMask != nil, correction.targetStrokes?.isEmpty == false {
            if let brush = try? HealingTargetMask.image(correction, extent: extent, hard: true, includeObject: false) {
                diagnostics.image("03a-brush-additions", brush, context: context, mask: true)
            }
            if let exclusions { diagnostics.image("03b-brush-exclusions", exclusions, context: context, mask: true) }
        }
        diagnostics?.image("04-shadow-mask", shadow?.matte ?? CIImage(color: .black).cropped(to: extent), context: context, mask: true)
        diagnostics?.image("05-morphology", core, context: context, mask: true)
        diagnostics?.image("06-inference-mask", CIImage(cvPixelBuffer: maskBuffer, options: [.colorSpace: NSNull()]), context: context, mask: true)
        diagnostics?.image("07-compositing-mask", composite, context: context, mask: true)
        diagnostics?.image("08-crop", input.clampedToExtent().cropped(to: crop), context: context)
        diagnostics?.image("09-inference-image", CIImage(cvPixelBuffer: imageBuffer, options: [.colorSpace: sRGB]), context: context)
        try Task.checkCancellation()
        let inference = ContinuousClock.now
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: imageBuffer), "mask": MLFeatureValue(pixelBuffer: maskBuffer)
        ]))
        diagnostics?.phase("inference", since: inference)
        try Task.checkCancellation()
        guard let pixels = output.featureValue(for: "output")?.imageBufferValue else { throw InpaintingError.invalidModel }
        var fill = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: sRGB])
        diagnostics?.image("10-model-output", fill, context: context)
        let post = ContinuousClock.now
        if options.refineColors, correction.objectMask != nil, relativeSize >= 0.24, extent.contains(crop),
           let palette = try InpaintingColorRefinement.palette(from: source, inferenceMask: inferenceMask, context: context) {
            fill = InpaintingColorRefinement.apply(to: fill, target: core, palette: palette)
        }
        guard let data = context.pngRepresentation(of: fill, format: .RGBA8, colorSpace: sRGB),
              let patchMask = context.pngRepresentation(of: composite, format: .L8, colorSpace: gray)
        else { throw InpaintingError.invalidModel }
        try Task.checkCancellation()
        let normalized = CGRect(x: (crop.minX - extent.minX) / extent.width, y: (crop.minY - extent.minY) / extent.height,
                                width: crop.width / extent.width, height: crop.height / extent.height)
        let repair = ImageRepair(correction: correction, patchPNG: data, patchRect: normalized,
                                 patchMaskPNG: patchMask, usesInpainting: true)
        diagnostics?.phase("postProcessingAndEncoding", since: post)
        diagnostics?.image("11-reconstruction", fill, context: context)
        if let diagnostics {
            let start = ContinuousClock.now
            let result = try ImageRepairRenderer.apply(input, repairs: [repair])
            diagnostics.image("12-composited", result, context: context)
            diagnostics.phase("diagnosticCompositeAndExport", since: start)
        }
        return repair
    }

    static func window(extent: CGRect, target: CGRect, mode: InpaintingOptions.Context) -> CGRect {
        let longest = max(extent.width, extent.height)
        let shortest = min(extent.width, extent.height)
        let targetSide = max(target.width, target.height)
        if mode == .wholePhoto {
            return CGRect(x: extent.midX - longest / 2, y: extent.midY - longest / 2, width: longest, height: longest)
        }
        let objectFraction = target.width * target.height / (extent.width * extent.height)
        let desired = max(128, targetSide * (objectFraction >= 0.06 ? 1.85 : 2.45))
        let cap = max(shortest, min(longest, targetSide * 1.16))
        let side = min(longest, min(cap, desired))
        return CGRect(x: side > extent.width ? extent.midX - side / 2 : min(extent.maxX - side, max(extent.minX, target.midX - side / 2)),
                      y: side > extent.height ? extent.midY - side / 2 : min(extent.maxY - side, max(extent.minY, target.midY - side / 2)),
                      width: side, height: side)
    }

    private static func buffer(_ image: CIImage, grid: CGRect, format: OSType, colorSpace: CGColorSpace,
                               context: CIContext) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(grid.width), Int(grid.height), format,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { throw InpaintingError.invalidModel }
        context.render(image, to: buffer, bounds: grid, colorSpace: colorSpace)
        return buffer
    }
}

private extension CGRect {
    var isFiniteRect: Bool { [minX, minY, width, height].allSatisfy(\.isFinite) }
}
