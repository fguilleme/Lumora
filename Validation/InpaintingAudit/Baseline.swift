import CoreImage
import CoreML
import Foundation
@testable import LumoraCore

enum BaselineInpaintingRenderer {
    static func generate(_ input: CIImage, correction: ManualBlemishCorrection,
                         context: CIContext) throws -> (Data, CGRect) {
        guard InpaintingModelStore.isInstalled else { throw InpaintingError.modelMissing }
        try Task.checkCancellation()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try MLModel(contentsOf: InpaintingModelStore.modelURL, configuration: configuration)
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
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            photo.key: MLFeatureValue(pixelBuffer: imageBuffer),
            matte.key: MLFeatureValue(pixelBuffer: maskBuffer)
        ]))
        try Task.checkCancellation()
        guard let pixels = output.featureNames.sorted().compactMap({ output.featureValue(for: $0)?.imageBufferValue }).first
        else { throw InpaintingError.invalidModel }
        var fill = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: sRGB])
        if let palette {
            let target = resized(targetMask, crop: crop, width: Int(fill.extent.width), height: Int(fill.extent.height))
            fill = InpaintingColorRefinement.apply(to: fill, target: target, palette: palette)
        }
        guard let data = context.pngRepresentation(of: fill, format: .RGBA8, colorSpace: sRGB)
        else { throw InpaintingError.invalidModel }
        return (data, CGRect(x: (crop.minX-e.minX)/e.width, y: (crop.minY-e.minY)/e.height,
                             width: crop.width/e.width, height: crop.height/e.height))
    }
}
