import SwiftUI

struct ColorGradingView: View {
    let grading: ColorGrading
    @Binding var selected: GradingRange
    @Binding var selectedID: String
    let onBegin: (String) -> Void
    let onChange: (ColorGrading) -> Void
    let onEnd: () -> Void
    @Binding var editingRange: GradingRange?
    private var currentTint: Color {
        ColorWheel.tint(hue: grading[selected].hue, saturation: grading[selected].saturation)
    }

    var body: some View {
        VStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(GradingRange.allCases) { range in
                            Button {
                                onEnd(); selected = range
                            } label: {
                                Text(range == .global ? String(localized: "Whole photo") : range.title)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(CompactEditorButtonStyle(selected: selected == range, segment: true))
                            .accessibilityAddTraits(selected == range ? .isSelected : [])
                            .accessibilityIdentifier("grading-range-\(range.rawValue)")
                            .id(range)
                        }
                    }
                }
                .onChange(of: selected) { _, range in
                    withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(range, anchor: .center) }
                }
                .onAppear { proxy.scrollTo(selected, anchor: .center) }
            }
            .dimsDuringAdjustment()
            HStack(spacing: 10) {
                Button { onEnd(); editingRange = selected } label: {
                    HStack(spacing: 7) {
                        Circle().fill(currentTint)
                            .frame(width: 26, height: 26)
                            .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 1))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(grading[selected].saturation == 0 ? "Choose a tint" : "Current tint")
                                .font(.caption)
                            Text(grading[selected].saturation == 0 ? String(localized: "No tint applied")
                                 : String(format: NSLocalizedString("Intensity %d", comment: "Grading tint"), Int(grading[selected].saturation)))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }.frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("grading-color-picker")
                Spacer(minLength: 0)
                GradingPresetSelector(grading: grading) { preset in
                    onEnd(); onBegin("Grading · " + preset.title); onChange(preset.settings); onEnd()
                }
                Button {
                    onEnd(); var updated = grading; updated[selected] = GradingWheel(); onChange(updated)
                } label: { Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44) }
                .accessibilityLabel(String(format: NSLocalizedString("Reset grading for %@", comment: "Color grading"), selected.title))
                .accessibilityIdentifier("grading-range-reset")
            }
            .dimsDuringAdjustment()
            LinearAdjustmentControl(parameters: parameters, selectedID: $selectedID,
                onBegin: { onBegin("Grading · \($0.title)") },
                onChange: { parameter, value in update(parameter.id, value) }, onEnd: onEnd,
                onReset: { parameter in update(parameter.id, parameter.resetValue) })
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("grading-content")
        .onDisappear(perform: onEnd)
    }
    private var parameters: [LinearAdjustmentParameter] {
        [
            .init(id: "saturation", title: String(localized: "Intensity"), value: grading[selected].saturation, range: 0...100, step: 1, precision: 0, resetValue: 0),
            .init(id: "hue", title: String(localized: "Hue"), value: grading[selected].hue,
                  range: 0...360, step: 1, precision: 0, unit: "°", resetValue: 0, valueSwatch: currentTint),
            .init(id: "luminance", title: String(localized: "Luminance"), value: grading[selected].luminance, range: -100...100, step: 1, precision: 0, resetValue: 0),
            .init(id: "blending", title: String(localized: "Blending"), value: grading.blending, range: 0...100, step: 1, precision: 0, resetValue: 50),
            .init(id: "balance", title: String(localized: "Balance"), value: grading.balance, range: -100...100, step: 1, precision: 0, resetValue: 0)
        ]
    }
    private func update(_ id: String, _ value: Double) {
        var updated = grading
        switch id {
        case "luminance": updated[selected].luminance = value
        case "hue": updated[selected].hue = value
        case "saturation": updated[selected].saturation = value
        case "blending": updated.blending = value
        case "balance": updated.balance = value
        default: return
        }
        onChange(updated)
    }
}

struct GradingWheelEditor: View {
    let grading: ColorGrading
    let range: GradingRange
    let onBegin: (String) -> Void
    let onChange: (ColorGrading) -> Void
    let onEnd: () -> Void
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 345 && !dynamicTypeSize.isAccessibilitySize {
                let diameter = max(0, min(280, geometry.size.height, geometry.size.width - 104))
                HStack(spacing: 8) {
                    wheel.frame(width: diameter, height: diameter)
                    VStack(alignment: .leading, spacing: 6) {
                        details
                        resetButton
                        doneButton
                    }
                    .frame(width: 84)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let diameter = max(0, min(280, geometry.size.width - 24, geometry.size.height - 44))
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        ScrollView(.horizontal, showsIndicators: false) { details }
                        resetButton
                        doneButton
                    }
                    .padding(.horizontal, 12)
                    wheel.frame(width: diameter, height: diameter)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear(perform: onEnd)
    }

    private var wheel: some View {
        ColorWheel(hue: grading[range].hue, saturation: grading[range].saturation,
                   title: range.title, identifier: "grading-wheel", selected: true,
                   onBegin: { onBegin("Grading · \(range.title)") },
                   onChange: { hue, saturation in
                       var updated = grading
                       updated[range].hue = hue; updated[range].saturation = saturation
                       onChange(updated)
                   }, onEnd: onEnd)
    }
    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(range == .global ? String(localized: "Whole photo") : range.title)
                .font(.caption.weight(.medium))
            Text(String(format: NSLocalizedString("Hue %d° · intensity %d", comment: "Selected grading color"),
                        Int(grading[range].hue), Int(grading[range].saturation)))
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("grading-wheel-info")
    }

    private var resetButton: some View {
        Button {
            onEnd(); onBegin(String(localized: "Remove tint"))
            var updated = grading
            updated[range].saturation = 0
            onChange(updated); onEnd()
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove tint")
        .accessibilityIdentifier("grading-clear-tint")
    }

    private var doneButton: some View {
        Button {
            onEnd()
            onClose()
        } label: {
            Text("Done")
                .font(.caption.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.mint)
        .accessibilityIdentifier("grading-wheel-done")
    }
}
