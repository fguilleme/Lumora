import CoreGraphics
import Foundation

/// Presentation-only input at the selected mixer's position in the development graph.
/// Excluding that mixer's values keeps the preview stable while its ruler moves.
struct MixerCoverageSource: Equatable, Sendable {
    var url: URL
    var state: EditState
    var local: EditState?
    var mask: LocalMask?

    init(url: URL, state saved: EditState, maskID: UUID?) {
        self.url = url
        var state = saved.renderingState
        if let index = state.masks.firstIndex(where: { $0.id == maskID }) {
            var mask = state.masks[index]
            if !mask.isVisible { mask.opacity = 0 }
            local = Self.beforeMixer(mask.adjustments.editState)
            mask.adjustments = LocalAdjustmentState()
            self.mask = mask
            state.masks = Array(state.masks.prefix(index))
        } else {
            state.masks = []
            state = Self.beforeMixer(state)
        }
        state.depthLens = nil; state.depthLighting = nil
        state.creative = CreativeEffectStack()
        state.effects.grain = 0
        state.effects.cinematicGlowIntensity = 0
        for index in state.masks.indices { state.masks[index].adjustments.effects.grain = 0 }
        self.state = state
    }

    private static func beforeMixer(_ state: EditState) -> EditState {
        var result = state
        result.colorMixer = ColorMixer(); result.colorGrading = ColorGrading()
        result.effects = EffectsSettings(); result.detail = DetailSettings()
        var healing = BeautyState()
        healing.amount = state.beauty.amount; healing.corrections = state.beauty.corrections
        result.beauty = healing
        return result
    }
}

struct MixerCoverageRequest: Equatable, Sendable {
    var source: MixerCoverageSource
    var channel: MixerChannel
}

enum ColorMixerCoverage {
    static func weight(red: Double, green: Double, blue: Double, channel: MixerChannel) -> Double {
        let chroma = max(red, green, blue) - min(red, green, blue)
        guard chroma > 1e-12 else { return 0 }
        let hue = HSLColor(red: red, green: green, blue: blue).hue
        let bands = HSLMixer.weights(hue: hue)
        let weight = bands.lower == channel ? 1 - bands.upperWeight : bands.upper == channel ? bands.upperWeight : 0
        return weight * TonalResponse.smoothstep(0.015, 0.12, chroma)
    }

    static func make(from image: CGImage, matte: [Float]?, channel: MixerChannel) throws -> CGImage? {
        let width = image.width, height = image.height, rowBytes = width * 4
        guard width > 0, height > 0 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: rowBytes, space: space, bitmapInfo: info) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, matte == nil || matte?.count == width * height else { return nil }
        for y in 0..<height {
            try Task.checkCancellation()
            for x in 0..<width {
                let pixel = y * width + x, i = pixel * 4
                let opacity = Double(pixels[i + 3]) / 255
                let coverage = opacity > 0 ? weight(red: Double(pixels[i]) / (255 * opacity),
                    green: Double(pixels[i + 1]) / (255 * opacity), blue: Double(pixels[i + 2]) / (255 * opacity), channel: channel) : 0
                let alpha = UInt8((min(1, max(0, coverage * Double(matte?[pixel] ?? 1) * opacity)) * 150).rounded())
                pixels[i] = 0; pixels[i + 1] = UInt8(Double(alpha) * 0.85)
                pixels[i + 2] = UInt8(Double(alpha) * 0.76); pixels[i + 3] = alpha
            }
        }
        return pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: rowBytes, space: space, bitmapInfo: info)?.makeImage()
        }
    }
}
