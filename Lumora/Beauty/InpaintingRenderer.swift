import CoreImage
import CoreML
import Foundation

enum InpaintingRenderer {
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
        let side = min(max(e.width, e.height), max(128, max(target.width, target.height) * 2.5))
        let crop = CGRect(x: side > e.width ? e.midX-side/2 : min(e.maxX-side, max(e.minX, target.midX-side/2)),
                          y: side > e.height ? e.midY-side/2 : min(e.maxY-side, max(e.minY, target.midY-side/2)),
                          width: side, height: side)
        let w = photoConstraint.pixelsWide, h = photoConstraint.pixelsHigh
        func buffer(_ image: CIImage, width: Int, height: Int, format: OSType, color: CGColorSpace?) throws -> CVPixelBuffer {
            var output: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &output) == kCVReturnSuccess,
                  let output else { throw InpaintingError.invalidModel }
            let resized = image.clampedToExtent().cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(width)/side, y: CGFloat(height)/side))
            context.render(resized, to: output, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: color)
            return output
        }
        let mask = try HealingTargetMask.image(correction, extent: e)
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.02])
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(1, side/CGFloat(w)*3)])
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { throw InpaintingError.invalidModel }
        let imageBuffer = try buffer(input, width: w, height: h, format: photoConstraint.pixelFormatType, color: sRGB)
        let maskBuffer = try buffer(mask, width: matteConstraint.pixelsWide, height: matteConstraint.pixelsHigh,
                                   format: matteConstraint.pixelFormatType, color: CGColorSpaceCreateDeviceGray())
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            photo.key: MLFeatureValue(pixelBuffer: imageBuffer),
            matte.key: MLFeatureValue(pixelBuffer: maskBuffer)
        ]))
        try Task.checkCancellation()
        guard let pixels = output.featureNames.sorted().compactMap({ output.featureValue(for: $0)?.imageBufferValue }).first,
              let data = context.pngRepresentation(of: CIImage(cvPixelBuffer: pixels, options: [.colorSpace: sRGB]),
                    format: .RGBA8, colorSpace: sRGB) else { throw InpaintingError.invalidModel }
        return (data, CGRect(x: (crop.minX-e.minX)/e.width, y: (crop.minY-e.minY)/e.height,
                             width: crop.width/e.width, height: crop.height/e.height))
    }
}
