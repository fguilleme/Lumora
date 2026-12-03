import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Shared development graph for base adjustments, masks, and imported Creative looks.
enum DevelopmentRenderer {
    static func apply(_ input: CIImage, state: EditState, deferDetail: Bool = false,
                      cube: (EditState) throws -> Data) throws -> CIImage {
        var image = input
        if state.temperature != 0 || state.tint != 0 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            // Source is already developed at its as-shot WB, including RAW. Apply a relative adaptation once.
            filter.neutral = CIVector(x: 6500, y: 0)
            filter.targetNeutral = CIVector(x: 6500 + state.temperature * 35, y: state.tint * 0.6)
            guard let output = filter.outputImage else { throw PhotoError.renderFailed }
            image = output
        }
        if state.exposure != 0 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = image
            filter.ev = Float(state.exposure)
            guard let output = filter.outputImage else { throw PhotoError.renderFailed }
            image = output
        }
        image = try HighlightRecoveryRenderer.recover(image, highlights: state.highlights)
        let colorState = colorCubeState(for: state)
        // Keep the established graph for documents whose metadata previously
        // enabled an identity cube; change its cache key, not their output pixels.
        let legacyIdentityCube = state.aiImage != nil || state.presetBlend != nil
            || !state.repairs.isEmpty || !state.suspendedSections.isEmpty
        if colorState != EditState() || legacyIdentityCube {
            let extended = image
            image = try HighlightRecoveryRenderer.bounded(image)
            let data = try cube(colorState)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let filter = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                    kCIInputImageKey: image, "inputCubeDimension": 32,
                    "inputCubeData": data, "inputColorSpace": space
                  ]), let output = filter.outputImage else { throw PhotoError.renderFailed }
            image = try HighlightRecoveryRenderer.restoring(output, from: extended)
        }
        image = try EffectsRenderer.applyBeforeDetail(image, settings: state.effects)
        if deferDetail { return image }
        image = try DetailRenderer.apply(image, settings: state.detail)
        var finishing = state.effects; finishing.grain = 0
        image = try EffectsRenderer.applyFinishing(image, settings: finishing)
        return image
    }

    /// Only these controls enter TonalResponse/GradingTransform. Document assets,
    /// repairs and preset snapshots must not invalidate an identical color LUT.
    static func colorCubeState(for state: EditState) -> EditState {
        var color = EditState()
        color.contrast = state.contrast
        color.highlights = max(0, state.highlights)
        color.shadows = state.shadows; color.whites = state.whites; color.blacks = state.blacks
        color.vibrance = state.vibrance; color.saturation = state.saturation
        color.curves = state.curves
        color.colorMixer = state.colorMixer; color.colorGrading = state.colorGrading
        return color
    }
}
