import SwiftUI

struct GradingPresetSelector: View {
    let grading: ColorGrading
    let apply: (ColorGradingPreset) -> Void
    private var selected: ColorGradingPreset? { ColorGradingPreset.matching(grading) }
    private let tonalRanges: [GradingRange] = [.shadows, .midtones, .highlights]
    var body: some View {
        Menu {
            presetButton(.neutral)
            ForEach(ColorGradingPreset.Family.allCases, id: \.self) { family in
                Section(family.title) {
                    ForEach(ColorGradingPreset.allCases.filter { $0.family == family }) { presetButton($0) }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Label("Styles", systemImage: "sparkles").font(.caption)
                HStack(spacing: 5) {
                    Text(selected?.title ?? String(localized: "Custom"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        .accessibilityIdentifier("grading-preset-status")
                    HStack(spacing: 3) {
                        ForEach(tonalRanges) { range in
                            Circle()
                                .fill(tintPreview(grading[range]))
                                .frame(width: 9, height: 9)
                                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                        }
                    }
                    .fixedSize()
                    .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityLabel("Grading presets")
        .accessibilityValue(selected?.title ?? String(localized: "Custom"))
        .accessibilityHint(tonesDescription)
        .accessibilityIdentifier("grading-presets-menu")
        .dimsDuringAdjustment()
    }

    private func tintPreview(_ wheel: GradingWheel) -> Color {
        guard wheel.saturation > 0 else { return .secondary.opacity(0.35) }
        // The small swatches identify hues even at the low intensities used by styles.
        return Color(hue: wheel.hue / 360, saturation: max(0.35, wheel.saturation / 100), brightness: 0.95)
    }

    private var tonesDescription: String {
        tonalRanges.map { range in
            let wheel = grading[range]
            let tint = wheel.saturation == 0 ? String(localized: "No tint applied")
                : String(format: NSLocalizedString("Hue %d° · intensity %d", comment: "Selected grading color"),
                         Int(wheel.hue), Int(wheel.saturation))
            return "\(range.title), \(tint)"
        }.joined(separator: ". ")
    }
    private func presetButton(_ preset: ColorGradingPreset) -> some View {
        Button { apply(preset) } label: {
            if selected == preset { Label(preset.title, systemImage: "checkmark") }
            else { Text(preset.title) }
        }
        .accessibilityIdentifier("grading-preset-" + preset.id)
        .accessibilityAddTraits(selected == preset ? .isSelected : [])
    }
}
