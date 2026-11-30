import SwiftUI

struct ColorGradingView: View {
    let grading: ColorGrading
    @Binding var selected: GradingRange
    @Binding var selectedID: String
    let onBegin: (String) -> Void
    let onChange: (ColorGrading) -> Void
    let onEnd: () -> Void
    @State private var editingRange: GradingRange?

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
                        Circle().fill(Color(hue: grading[selected].hue / 360,
                                            saturation: grading[selected].saturation / 100, brightness: 1))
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
        .sheet(item: $editingRange) { range in
            GradingWheelEditor(grading: grading, range: range,
                               onBegin: onBegin, onChange: onChange, onEnd: onEnd)
                .presentationDetents([.height(560), .large])
                .presentationDragIndicator(.visible)
        }
        .onDisappear(perform: onEnd)
    }
    private var parameters: [LinearAdjustmentParameter] {
        [
            .init(id: "saturation", title: String(localized: "Intensity"), value: grading[selected].saturation, range: 0...100, step: 1, precision: 0, resetValue: 0),
            .init(id: "hue", title: String(localized: "Hue"), value: grading[selected].hue, range: 0...360, step: 1, precision: 0, unit: "°", resetValue: 0),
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

private struct GradingWheelEditor: View {
    let grading: ColorGrading
    let range: GradingRange
    let onBegin: (String) -> Void
    let onChange: (ColorGrading) -> Void
    let onEnd: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                ViewThatFits(in: .horizontal) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        HStack(spacing: 16) {
                            wheel.frame(width: 220, height: 220)
                            details.frame(width: 300)
                        }
                    }
                    VStack(spacing: 12) {
                        wheel.frame(width: 280, height: 280)
                        details
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(.black)
            .navigationTitle(range == .global ? String(localized: "Whole photo") : range.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onEnd(); dismiss() }
                        .accessibilityIdentifier("grading-wheel-done")
                }
            }
            .onDisappear(perform: onEnd)
        }
        .tint(.mint)
        .preferredColorScheme(.dark)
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
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Circle().fill(Color(hue: grading[range].hue / 360,
                                    saturation: grading[range].saturation / 100, brightness: 1))
                    .frame(width: 32, height: 32)
                    .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 1))
                    .accessibilityIdentifier("grading-current-color")
                Text(String(format: NSLocalizedString("Hue %d° · intensity %d", comment: "Selected grading color"),
                            Int(grading[range].hue), Int(grading[range].saturation)))
                    .font(.subheadline.monospacedDigit())
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("grading-wheel-info")
            Text("Move around the wheel to choose a tint. Move away from the center to increase its intensity.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Remove tint", systemImage: "arrow.counterclockwise") {
                onEnd(); onBegin(String(localized: "Remove tint"))
                var updated = grading
                updated[range].saturation = 0
                onChange(updated); onEnd()
            }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
            .accessibilityIdentifier("grading-clear-tint")
        }
    }
}
