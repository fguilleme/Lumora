import SwiftUI

struct ColorMixerView: View {
    let mixer: ColorMixer
    let onBegin: (String) -> Void
    let onChange: (MixerChannel, MixerAdjustment) -> Void
    let onEnd: () -> Void
    @Binding var channel: MixerChannel
    @Binding var selectedID: String
    @Binding var showsZones: Bool
    var preparingZones = false

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(MixerChannel.allCases) { item in
                        Button { onEnd(); channel = item } label: {
                            if item == channel { Label(item.title, systemImage: "checkmark") }
                            else { Text(item.title) }
                        }
                        .accessibilityIdentifier("mixer-band-\(item.rawValue)")
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(Color(hue: channel.center / 360, saturation: 0.8, brightness: 0.95))
                            .frame(width: 22, height: 22)
                        Text(channel.title).font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.down").font(.caption2)
                    }.frame(minHeight: 44)
                }
                .accessibilityLabel("Color in the photo")
                .accessibilityValue(channel.title)
                .accessibilityIdentifier("mixer-color-menu")
                Spacer(minLength: 0)
                Button { showsZones.toggle() } label: {
                    Label("Areas", systemImage: showsZones ? "eye.fill" : "eye")
                }
                .buttonStyle(CompactEditorButtonStyle(selected: showsZones))
                .accessibilityAddTraits(showsZones ? .isSelected : [])
                .accessibilityIdentifier("mixer-show-areas")
                if preparingZones { ProgressView().controlSize(.small).accessibilityLabel("Preparing affected areas") }
                Button {
                    onEnd(); onChange(channel, MixerAdjustment())
                } label: { Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44) }
                .accessibilityLabel(String(format: NSLocalizedString("Reset %@ range", comment: "Color mixer"), channel.title))
                .accessibilityIdentifier("mixer-range-reset")
            }
            .padding(.horizontal, 4)
            .dimsDuringAdjustment()
            LinearAdjustmentControl(parameters: parameters, selectedID: $selectedID,
                onBegin: { onBegin("\(channel.title) · \($0.title)") },
                onChange: { parameter, value in
                    guard let component = MixerComponent(rawValue: parameter.id) else { return }
                    var updated = mixer[channel]; updated[component] = value; onChange(channel, updated)
                }, onEnd: onEnd,
                onReset: { parameter in
                    guard let component = MixerComponent(rawValue: parameter.id) else { return }
                    var updated = mixer[channel]; updated[component] = 0; onChange(channel, updated)
                })
                .id(channel)
        }.padding(.horizontal, 10).padding(.bottom, 6)
            .onDisappear(perform: onEnd)
    }
    private var parameters: [LinearAdjustmentParameter] {
        MixerComponent.allCases.map { component in
            LinearAdjustmentParameter(id: component.rawValue, title: component.title,
                value: mixer[channel][component], range: -100...100, step: 1, precision: 0, resetValue: 0)
        }
    }
}
