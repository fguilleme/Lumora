import CoreImage
import Foundation

/// Repair geometry is canonical, before crop and other photographic adjustments.
struct ImageRepair: Codable, Sendable, Equatable, Identifiable {
    var correction: ManualBlemishCorrection
    var patchPNG: Data?
    var patchRect: CGRect?
    /// PNG coverage in patch coordinates. Older repairs still use their original vector/instance matte.
    var patchMaskPNG: Data?
    var usesInpainting = false
    var id: UUID { correction.id }

    static func needsInpainting(_ correction: ManualBlemishCorrection) -> Bool {
        if correction.objectMask != nil { return true }
        let bounds = HealingTargetMask.bounds(correction, extent: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        return bounds.width * bounds.height > 3000 || max(bounds.width, bounds.height) > 85
    }
}

enum ImageRepairRenderer {
    static func apply(_ input: CIImage, repairs: [ImageRepair]) throws -> CIImage {
        var image = input
        for repair in repairs where repair.correction.enabled {
            if repair.usesInpainting {
                guard let data = repair.patchPNG, let normalized = repair.patchRect,
                      let patch = CIImage(data: data, options: [.applyOrientationProperty: true]) else { continue }
                let e = input.extent
                let rect = CGRect(x: e.minX + normalized.minX * e.width,
                                  y: e.minY + normalized.minY * e.height,
                                  width: normalized.width * e.width, height: normalized.height * e.height)
                let placed = place(patch, in: rect)
                if let data = repair.patchMaskPNG,
                   let coverage = CIImage(data: data, options: [.colorSpace: NSNull()]) {
                    let opacity = repair.correction.validated.strength / 100
                    let black = CIImage(color: .black).cropped(to: e)
                    let coverageInPhoto = place(coverage, in: rect).composited(over: black)
                    let mask = coverageInPhoto
                        .applyingFilter("CIColorMatrix", parameters: [
                            "inputRVector": CIVector(x: opacity, y: 0, z: 0, w: 0),
                            "inputGVector": CIVector(x: 0, y: opacity, z: 0, w: 0),
                            "inputBVector": CIVector(x: 0, y: 0, z: opacity, w: 0)
                        ])
                    // The RGB model does not reconstruct transparency. Retain the source alpha.
                    let replacement = balanced(placed, using: coverageInPhoto, correction: repair.correction, extent: e)
                        .applyingFilter("CIBlendWithAlphaMask", parameters: [
                        kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: e),
                        kCIInputMaskImageKey: image
                    ])
                    image = replacement.applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask
                    ]).cropped(to: e)
                    continue
                }
                var correction = repair.correction
                // Strength is applied here so the generated pixels remain reusable.
                correction.strength = 100
                let mask = try HealingTargetMask.image(correction, extent: e)
                let adjusted = balanced(placed, using: mask, correction: correction, extent: e)
                let mixed = try FXBlend.mix(image, adjusted.composited(over: image), amount: repair.correction.strength / 100)
                image = mixed.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask
                ]).cropped(to: e)
            } else {
                image = try ManualHealingRenderer.apply(image, corrections: [repair.correction])
            }
        }
        return image
    }

    private static func balanced(_ image: CIImage, using coverage: CIImage,
                                 correction: ManualBlemishCorrection, extent: CGRect) -> CIImage {
        let exposure = correction.validated.repairExposure ?? 0
        guard exposure != 0 else { return image }
        let bounds = HealingTargetMask.bounds(correction, extent: extent)
        // Ease the change inward so bright edges and thin handles do not reveal the original outline.
        let transition = max(1, min(bounds.width, bounds.height) * 0.08)
        let remaining = coverage.cropped(to: extent).clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: transition * 0.5])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: transition * 0.65])
            .cropped(to: extent)
        let adjusted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        return adjusted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: remaining
        ]).cropped(to: image.extent)
    }

    private static func place(_ image: CIImage, in rect: CGRect) -> CIImage {
        image.transformed(by: CGAffineTransform(scaleX: rect.width / image.extent.width,
                                                y: rect.height / image.extent.height))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}
