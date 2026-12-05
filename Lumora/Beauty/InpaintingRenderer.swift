import CoreImage
import CoreML
import Foundation

enum InpaintingRenderer {
    static func generate(_ input: CIImage, correction: ManualBlemishCorrection,
                         context: CIContext, diagnostics: InpaintingDiagnostics? = nil) throws -> ImageRepair {
        guard InpaintingModelStore.isInstalled else { throw InpaintingError.modelMissing }
        try Task.checkCancellation()
        let load = ContinuousClock.now
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: InpaintingModelStore.modelURL, configuration: configuration)
        diagnostics?.phase("modelLoad", since: load)
        let prepare = ContinuousClock.now
        let inputs = model.modelDescription.inputDescriptionsByName
        guard let photo = inputs.first(where: { $0.value.imageConstraint?.pixelFormatType == kCVPixelFormatType_32BGRA }),
              let photoConstraint = photo.value.imageConstraint,
              let matte = inputs.first(where: { $0.key != photo.key && $0.value.imageConstraint != nil }),
              let matteConstraint = matte.value.imageConstraint else { throw InpaintingError.invalidModel }
        let e = input.extent
        let target = HealingTargetMask.bounds(correction, extent: e)
        let targetSide = max(target.width, target.height)
        let w = photoConstraint.pixelsWide, h = photoConstraint.pixelsHigh
        let targetMask = try HealingTargetMask.image(correction, extent: e)
        let binaryMask = targetMask.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.02])
        func window(side: CGFloat) -> CGRect {
            CGRect(x: side > e.width ? e.midX - side / 2 : min(e.maxX - side, max(e.minX, target.midX - side / 2)),
                   y: side > e.height ? e.midY - side / 2 : min(e.maxY - side, max(e.minY, target.midY - side / 2)),
                   width: side, height: side)
        }
        func mask(for crop: CGRect, padding: CGFloat) -> CIImage {
            binaryMask.applyingFilter("CIMorphologyMaximum", parameters: [
                kCIInputRadiusKey: max(1, crop.width / CGFloat(w) * padding)
            ])
        }
        func resized(_ image: CIImage, crop: CGRect, width: Int, height: Int) -> CIImage {
            image.clampedToExtent().cropped(to: crop)
                .transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: .init(scaleX: CGFloat(width) / crop.width, y: CGFloat(height) / crop.height))
        }

        var crop = window(side: min(max(e.width, e.height), max(128, targetSide * 2.5)))
        var inferenceMask = mask(for: crop, padding: 3)
        var palette: [SIMD3<Float>]?
        // Keep real neighboring pixels in the model's view when a large object fits
        // in the photo and its surroundings have distinct surface colors.
        if correction.objectMask != nil, targetSide <= min(e.width, e.height),
           target.width * target.height >= e.width * e.height * 0.06 {
            let closer = window(side: min(min(e.width, e.height), max(128, targetSide * 1.65)))
            let widerMask = mask(for: closer, padding: 9)
            palette = try InpaintingColorRefinement.palette(
                from: resized(input, crop: closer, width: w, height: h),
                inferenceMask: resized(widerMask, crop: closer, width: w, height: h), context: context)
            if palette != nil { crop = closer; inferenceMask = widerMask }
        }

        func buffer(_ image: CIImage, width: Int, height: Int, format: OSType, color: CGColorSpace?) throws -> CVPixelBuffer {
            var output: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &output) == kCVReturnSuccess,
                  let output else { throw InpaintingError.invalidModel }
            context.render(resized(image, crop: crop, width: width, height: height), to: output,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: color)
            return output
        }
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { throw InpaintingError.invalidModel }
        let imageBuffer = try buffer(input, width: w, height: h, format: photoConstraint.pixelFormatType, color: sRGB)
        let maskBuffer = try buffer(inferenceMask, width: matteConstraint.pixelsWide, height: matteConstraint.pixelsHigh,
                                   format: matteConstraint.pixelFormatType, color: CGColorSpaceCreateDeviceGray())
        diagnostics?.phase("preparation", since: prepare)
        diagnostics?.measure("inferenceWidth", Double(w))
        diagnostics?.measure("inferenceHeight", Double(h))
        diagnostics?.measure("sourceCropWidth", crop.width)
        diagnostics?.measure("sourceCropHeight", crop.height)
        diagnostics?.measure("sourcePixelsPerInferencePixel", crop.width / CGFloat(w))
        diagnostics?.detail("computeUnitsRequested", "all")
        diagnostics?.image("03-user-selection", targetMask, context: context, mask: true)
        if let diagnostics, correction.objectMask != nil, correction.targetStrokes?.isEmpty == false {
            if let brush = try? HealingTargetMask.image(correction, extent: e, hard: true, includeObject: false) {
                diagnostics.image("03a-brush-additions", brush, context: context, mask: true)
            }
            if correction.targetStrokes?.contains(where: \.erase) == true,
               let exclusions = try? HealingTargetMask.image(correction, extent: e, hard: true, exclusions: true) {
                diagnostics.image("03b-brush-exclusions", exclusions, context: context, mask: true)
            }
        }
        diagnostics?.image("05-model-dilation", inferenceMask.cropped(to: e), context: context, mask: true)
        diagnostics?.image("06-inference-mask", CIImage(cvPixelBuffer: maskBuffer, options: [.colorSpace: NSNull()]),
                           context: context, mask: true)
        diagnostics?.image("07-compositing-mask", targetMask, context: context, mask: true)
        diagnostics?.image("08-crop", input.clampedToExtent().cropped(to: crop), context: context)
        diagnostics?.image("09-inference-image", CIImage(cvPixelBuffer: imageBuffer, options: [.colorSpace: sRGB]), context: context)
        try Task.checkCancellation()
        let inference = ContinuousClock.now
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            photo.key: MLFeatureValue(pixelBuffer: imageBuffer),
            matte.key: MLFeatureValue(pixelBuffer: maskBuffer)
        ]))
        diagnostics?.phase("inference", since: inference)
        try Task.checkCancellation()
        guard let pixels = output.featureNames.sorted().compactMap({ output.featureValue(for: $0)?.imageBufferValue }).first
        else { throw InpaintingError.invalidModel }
        var fill = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: sRGB])
        diagnostics?.image("10-model-output", fill, context: context)
        let post = ContinuousClock.now
        if let palette {
            let target = resized(targetMask, crop: crop, width: Int(fill.extent.width), height: Int(fill.extent.height))
            fill = InpaintingColorRefinement.apply(to: fill, target: target, palette: palette)
        }
        guard let data = context.pngRepresentation(of: fill, format: .RGBA8, colorSpace: sRGB)
        else { throw InpaintingError.invalidModel }
        let rect = CGRect(x: (crop.minX - e.minX) / e.width, y: (crop.minY - e.minY) / e.height,
                          width: crop.width / e.width, height: crop.height / e.height)
        let repair = ImageRepair(correction: correction, patchPNG: data, patchRect: rect, usesInpainting: true)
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
}
