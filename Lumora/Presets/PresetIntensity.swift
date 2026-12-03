import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// Immutable snapshots keep the amount independent of parameter values and Undo history.
/// Reference storage permits nested recipes without recursively sized EditState values.
final class PresetRenderBlend: Codable, Sendable, Equatable {
    let before: EditState
    let after: EditState
    let percent: Double
    let presetID: UUID?
    let maskID: UUID?

    init(before: EditState, after: EditState, percent: Double, presetID: UUID? = nil, maskID: UUID? = nil) {
        self.before = before; self.after = after
        self.percent = percent.isFinite ? min(100, max(0, percent)) : 100
        self.presetID = presetID; self.maskID = maskID
    }
    static func == (lhs: PresetRenderBlend, rhs: PresetRenderBlend) -> Bool {
        if lhs === rhs { return true }
        return lhs.percent == rhs.percent && lhs.presetID == rhs.presetID && lhs.maskID == rhs.maskID
            && lhs.before == rhs.before && lhs.after == rhs.after
    }
    func target(in current: EditState) -> EditState {
        if percent <= 0 { return after }
        var result = current
        result.presetBlend = after.presetBlend
        return result
    }
    func matches(_ current: EditState) -> Bool {
        var visible = current
        visible.presetBlend = percent <= 0 ? before.presetBlend : after.presetBlend
        return visible == (percent <= 0 ? before : after)
    }
    var renderCount: Int {
        if percent <= 0 { return before.presetRenderCount }
        if percent >= 100 { return after.presetRenderCount }
        return before.presetRenderCount + after.presetRenderCount
    }
}

extension EditState {
    var presetRenderCount: Int { presetBlend?.renderCount ?? 1 }

    /// Remove completed wrapper recipes from snapshots: normal preset browsing
    /// must not build an ever-growing tree of previous 100% presets.
    var compactPresetState: EditState {
        guard let blend = presetBlend else { return self }
        if blend.percent >= 100 { return blend.target(in: self).compactPresetState }
        if blend.percent <= 0 {
            var result = self
            result.presetBlend = blend.before.presetBlend
            return result.compactPresetState
        }
        return self
    }
}

enum PresetIntensity {
    /// Blend the completed visible images, rather than interpolating nonlinear
    /// photographic controls. Match the editor's visible Display P3 output,
    /// including endpoint clipping, so an overexposed preset still fades visually.
    static func mix(_ before: CIImage, _ after: CIImage, percent: Double) throws -> CIImage {
        if percent <= 0 { return before }
        if percent >= 100 { return after }
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let first = before.matchedFromWorkingSpace(to: space),
              let last = after.matchedFromWorkingSpace(to: space) else { throw PhotoError.renderFailed }
        let limits = ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                      "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)]
        let dissolve = CIFilter.dissolveTransition()
        dissolve.inputImage = first.applyingFilter("CIColorClamp", parameters: limits)
        dissolve.targetImage = last.applyingFilter("CIColorClamp", parameters: limits)
        dissolve.time = Float(percent / 100)
        guard let output = dissolve.outputImage?.matchedToWorkingSpace(from: space) else { throw PhotoError.renderFailed }
        return output.cropped(to: after.extent)
    }
    static func canBlend(_ before: EditState, _ after: EditState) -> Bool {
        before.compactPresetState.presetRenderCount + after.compactPresetState.presetRenderCount <= 16
    }
    static func state(from before: EditState, to after: EditState, percent: Double,
                      presetID: UUID? = nil, maskID: UUID? = nil) -> EditState {
        let percent = percent.isFinite ? min(100, max(0, percent)) : 100
        let source = before.compactPresetState, target = after.compactPresetState
        var result = percent <= 0 ? source : target
        result.presetBlend = PresetRenderBlend(before: source, after: target, percent: percent,
                                              presetID: presetID, maskID: maskID)
        return result
    }
}
