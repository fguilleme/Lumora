import SwiftUI

struct SmartEraserView: View {
    let session: EditorSession
    private let modelDownload = RepairModelDownload.shared
    @State private var selectedParameter = "eraser-size"
    #if DEBUG
    @State private var showDiagnostics = false
    #endif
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
                modelDownloadControls
                #if DEBUG
                Toggle("Inpainting diagnostics", isOn: Binding(get: { session.inpaintingDiagnosticsEnabled },
                                                                set: { session.inpaintingDiagnosticsEnabled = $0 }))
                    .font(.caption)
                if session.lastInpaintingDiagnostics != nil {
                    Button("View reconstruction stages", systemImage: "waveform.path") { showDiagnostics = true }
                        .font(.caption)
                }
                #endif
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
        }
        .accessibilityIdentifier("smart-eraser-controls")
        #if DEBUG
        .sheet(isPresented: $showDiagnostics) {
            if let directory = session.lastInpaintingDiagnostics { InpaintingDiagnosticsView(directory: directory) }
        }
        #endif
    }

    @ViewBuilder private var modelDownloadControls: some View {
        switch modelDownload.state {
        case .installed:
            EmptyView()
        case .idle, .failed:
            Button("Download offline repair model · 217 MB", systemImage: "arrow.down.circle") {
                modelDownload.start()
            }
            .accessibilityIdentifier("eraser-download-model")
            if case .failed(let message) = modelDownload.state {
                Text(message).accessibilityIdentifier("eraser-download-error")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(session.eraserMode == .object
                     ? "Object removal needs the offline repair model."
                     : "Small areas use a local source. Larger areas use the offline reconstruction model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .downloading:
            HStack(spacing: 12) {
                let bytes = modelDownload.downloadedBytes
                let fraction = Double(bytes) / Double(RepairModelDownload.totalBytes)
                ProgressView(value: fraction) {
                    Text(bytes == 0 ? "Connecting to download the repair model…" : "Downloading repair model…")
                } currentValueLabel: {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
                .tint(.mint)
                .accessibilityIdentifier("eraser-model-download-progress")
                Button {
                    modelDownload.cancel()
                } label: {
                    Text("Cancel")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("eraser-cancel-model-download")
            }
            .font(.caption)
        case .preparing:
            AnimatedLoadingMessage("Preparing repair model…", compact: true)
                .accessibilityIdentifier("eraser-model-preparing")
        }
    }
}

#if DEBUG
private struct InpaintingDiagnosticsView: View {
    let directory: URL

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    var body: some View {
        NavigationStack {
            List(files, id: \.self) { file in
                NavigationLink(file.lastPathComponent) {
                    ScrollView([.vertical, .horizontal]) {
                        if let image = UIImage(contentsOfFile: file.path) {
                            Image(uiImage: image).resizable().scaledToFit().frame(width: 720)
                        } else if let report = try? String(contentsOf: file, encoding: .utf8) {
                            Text(report).font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding()
                        }
                    }
                    .navigationTitle(file.lastPathComponent)
                    .toolbar { ShareLink(item: file) }
                }
            }
            .navigationTitle("Inpainting diagnostics")
            .toolbar { ShareLink(items: files) }
        }
    }
}
#endif
