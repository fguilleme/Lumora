import SwiftUI

struct SmartEraserView: View {
    let session: EditorSession
    @State private var selectedParameter = "eraser-size"
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if EditorSession.supportsEraserObjectMode {
                    Picker("Eraser mode", selection: Binding(get: { session.eraserMode }, set: session.setEraserMode)) {
                        Text("Object").tag(EditorSession.EraserMode.object)
                        Text("Brush").tag(EditorSession.EraserMode.brush)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("eraser-mode")
                }
                if let selected = session.selectedHealing,
                   let repair = session.state.repairs.first(where: { $0.id == selected.id }) {
                    Label(repair.usesInpainting ? "Offline reconstruction" : "Local source",
                          systemImage: repair.usesInpainting ? "sparkles" : "circle.dotted")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ManualHealingControls(session: session, general: true)
                if session.healingActive && !session.eraserObjectMode && session.selectedHealing == nil {
                    LinearAdjustmentControl(parameters: [
                        .init(id: "eraser-size", title: String(localized: "Size"),
                              value: session.eraserBrushDiameter, range: 12...160,
                              step: 1, precision: 0, unit: " pt", resetValue: 44)
                    ], selectedID: $selectedParameter,
                        onBegin: { _ in },
                        onChange: { _, value in session.eraserBrushDiameter = value },
                        onEnd: { },
                        onReset: { _ in session.eraserBrushDiameter = 44 })
                }
                if !session.repairModelInstalled {
                    Button("Download offline repair model · 217 MB", systemImage: "arrow.down.circle") {
                        session.downloadRepairModel()
                    }
                    .disabled(session.downloadingRepairModel)
                    .accessibilityIdentifier("eraser-download-model")
                    Text(session.eraserMode == .object
                         ? "Object removal needs the offline repair model."
                         : "Small areas use a local source. Larger areas use the offline reconstruction model.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if session.downloadingRepairModel {
                    AnimatedLoadingMessage("Downloading and preparing repair model…", compact: true)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
        }
        .accessibilityIdentifier("smart-eraser-controls")
    }
}
