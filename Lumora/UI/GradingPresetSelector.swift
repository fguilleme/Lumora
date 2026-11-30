import SwiftUI

struct GradingPresetSelector: View {
    let grading: ColorGrading
    let apply: (ColorGradingPreset) -> Void
    private var selected: ColorGradingPreset? { ColorGradingPreset.matching(grading) }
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
                Text(selected?.title ?? String(localized: "Custom"))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityIdentifier("grading-preset-status")
            }
            .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityLabel("Grading presets")
        .accessibilityValue(selected?.title ?? String(localized: "Custom"))
        .accessibilityIdentifier("grading-presets-menu")
        .dimsDuringAdjustment()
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
