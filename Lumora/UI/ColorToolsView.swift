import SwiftUI

struct ColorToolsView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case mixer = "Color Mixer"
        case grading = "Grading"
        var id: String { rawValue }
        var title: String { NSLocalizedString(rawValue, comment: "Color tools tab") }
        var explanation: String {
            switch self {
            case .mixer: String(localized: "Adjust colors already present in the photo.")
            case .grading: String(localized: "Add a tint to dark or bright areas.")
            }
        }
    }

    let mixer: ColorMixer
    let grading: ColorGrading
    let onBegin: (String) -> Void
    let onMixerChange: (MixerChannel, MixerAdjustment) -> Void
    let onGradingChange: (ColorGrading) -> Void
    let onEnd: () -> Void
    @Binding var mode: Mode
    @Binding var channel: MixerChannel
    @Binding var showsZones: Bool
    @Binding var editingRange: GradingRange?
    var preparingZones = false
    @State private var mixerParameter = MixerComponent.hue.rawValue
    @State private var gradingRange = GradingRange.shadows
    @State private var gradingParameter = "saturation"

    var body: some View {
        Group {
            if mode == .grading, let range = editingRange {
                GradingWheelEditor(grading: grading, range: range,
                                   onBegin: onBegin, onChange: onGradingChange, onEnd: onEnd,
                                   onClose: { editingRange = nil })
            } else {
                controls
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("color-tools-controls")
        .onDisappear(perform: onEnd)
    }

    private var controls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(Mode.allCases) { item in
                    Button { mode = item } label: {
                        Text(item.title).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactEditorButtonStyle(selected: mode == item, segment: true))
                    .accessibilityAddTraits(mode == item ? .isSelected : [])
                    .accessibilityIdentifier("color-tools-mode-\(item == .mixer ? "mixer" : "grading")")
                }
            }
            .padding(.horizontal, 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("color-tools-tabs")
            .onChange(of: mode) { _, _ in onEnd() }
            .dimsDuringAdjustment()
            Text(mode.explanation)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .accessibilityIdentifier("color-tools-purpose")

            ScrollView {
                if mode == .mixer {
                    ColorMixerView(mixer: mixer, onBegin: onBegin, onChange: onMixerChange, onEnd: onEnd,
                                   channel: $channel, selectedID: $mixerParameter,
                                   showsZones: $showsZones, preparingZones: preparingZones)
                } else {
                    ColorGradingView(grading: grading, selected: $gradingRange, selectedID: $gradingParameter,
                                     onBegin: onBegin, onChange: onGradingChange, onEnd: onEnd,
                                     editingRange: $editingRange)
                }
            }
            .accessibilityIdentifier(mode == .mixer ? "mixer-controls" : "grading-controls")
        }
    }
}
