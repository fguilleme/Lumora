import CoreImage
import Foundation

/// Repair geometry is canonical, before crop and other photographic adjustments.
struct ImageRepair: Codable, Sendable, Equatable, Identifiable {
    var correction: ManualBlemishCorrection
    var patchPNG: Data?
    var patchRect: CGRect?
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
                let placed = patch.transformed(by: CGAffineTransform(scaleX: rect.width / patch.extent.width,
                                                                     y: rect.height / patch.extent.height))
                    .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
                var correction = repair.correction
                // Strength is applied here so the generated pixels remain reusable.
                correction.strength = 100
                let mask = try HealingTargetMask.image(correction, extent: e)
                let mixed = try FXBlend.mix(image, placed.composited(over: image), amount: repair.correction.strength / 100)
                image = mixed.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask
                ]).cropped(to: e)
            } else {
                image = try ManualHealingRenderer.apply(image, corrections: [repair.correction])
            }
        }
        return image
    }
}
