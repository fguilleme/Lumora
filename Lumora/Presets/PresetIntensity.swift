import Foundation

/// Interpolate from a fixed before/after pair so repeated drags never accumulate.
enum PresetIntensity {
    static func canBlend(_ before: EditState, _ after: EditState) -> Bool {
        after.creative.effects.count + before.creative.effects.filter { old in
            !after.creative.effects.contains { $0.id == old.id }
        }.count <= 32
    }
    static func state(from before: EditState, to after: EditState, percent: Double) -> EditState {
        let t = percent.isFinite ? min(1, max(0, percent / 100)) : 1
        if t == 0 { return before }
        if t == 1 { return after }
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        var result = after
        for adjustment in Adjustment.allCases { result[adjustment] = mix(before[adjustment], after[adjustment]) }
        for channel in CurveChannel.allCases {
            let a = before.curves[channel], b = after.curves[channel]
            if a == b { continue }
            let points = (0..<ToneCurve.maximumPoints).map { index -> CurvePoint in
                let x = Double(index) / Double(ToneCurve.maximumPoints - 1)
                return CurvePoint(x: x, y: mix(a.evaluate(x), b.evaluate(x)))
            }
            result.curves[channel] = ToneCurve(points: points)
        }
        for channel in MixerChannel.allCases {
            for component in MixerComponent.allCases {
                result.colorMixer[channel][component] = mix(before.colorMixer[channel][component], after.colorMixer[channel][component])
            }
        }
        for range in GradingRange.allCases {
            let a = before.colorGrading[range], b = after.colorGrading[range]
            // Neutral wheels inherit the chromatic wheel's hue rather than rotating through red.
            let startHue = a.saturation == 0 ? b.hue : a.hue
            let endHue = b.saturation == 0 ? a.hue : b.hue
            let delta = (endHue - startHue + 540).truncatingRemainder(dividingBy: 360) - 180
            result.colorGrading[range] = GradingWheel(hue: startHue + delta * t,
                saturation: mix(a.saturation, b.saturation), luminance: mix(a.luminance, b.luminance))
        }
        result.colorGrading.blending = mix(before.colorGrading.blending, after.colorGrading.blending)
        result.colorGrading.balance = mix(before.colorGrading.balance, after.colorGrading.balance)
        for adjustment in EffectAdjustment.allCases { result.effects[adjustment] = mix(before.effects[adjustment], after.effects[adjustment]) }
        if before.effects.grainSize != after.effects.grainSize {
            result.effects.grainSize = mix(before.effects.grainSettings.size, after.effects.grainSettings.size)
        }
        if before.effects.grainIrregularity != after.effects.grainIrregularity {
            result.effects.grainIrregularity = mix(before.effects.grainSettings.irregularity, after.effects.grainSettings.irregularity)
        }
        for adjustment in DetailAdjustment.allCases { result.detail[adjustment] = mix(before.detail[adjustment], after.detail[adjustment]) }
        for adjustment in OpticsAdjustment.allCases { result.optics[adjustment] = mix(before.optics[adjustment], after.optics[adjustment]) }

        result.creative.effects = blendedEffects(before.creative.effects, after.creative.effects, t: t)
        // Geometry and mask shapes remain the preset's exact geometry at nonzero strength.
        // Their photographic adjustments still follow the percentage.
        for index in result.masks.indices {
            let target = after.masks[index]
            let source = before.masks.first { $0.id == target.id }
            let local = state(from: source?.adjustments.editState ?? EditState(),
                              to: target.adjustments.editState, percent: percent)
            result.masks[index].adjustments = LocalAdjustmentState(editState: local)
        }
        return result.validated
    }

    private static func blendedEffects(_ before: [CreativeEffect], _ after: [CreativeEffect], t: Double) -> [CreativeEffect] {
        if before == after { return after }
        // Shared identities retain their position and interpolate their controls.
        let retained = before.filter { old in !after.contains { $0.id == old.id } }.map { old in
            var value = old
            value.opacity *= 1 - t
            return value
        }
        let added = after.map { target in
            var value = target
            if let source = before.first(where: { $0.id == target.id && $0.kind == target.kind }) {
                value.opacity = source.opacity + (target.opacity - source.opacity) * t
                for parameter in target.kind.descriptor.parameters where parameter.id != "style" {
                    value[parameter.id] = source[parameter.id] + (target[parameter.id] - source[parameter.id]) * t
                }
            } else { value.opacity *= t }
            return value
        }
        return retained + added
    }
}
