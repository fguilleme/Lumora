import SwiftUI
import UniformTypeIdentifiers

struct PresetsView: View {
    let session: EditorSession
    @Bindable var controller: PresetController
    let state: EditState
    let onApply: (Preset) -> Void
    @State private var showingCreate = false
    @State private var createName = ""
    @State private var selectedSections = PresetSection.photographicDefaults
    @State private var renamePreset: Preset?
    @State private var renameName = ""
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDocument: PresetFileDocument?
    @State private var exportName = "Lumora Preset"
    @State private var amountPresetID: UUID?
    @State private var amountParameterID = "preset-amount"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("My presets").font(.headline)
                    Spacer()
                    Button { showingImporter = true } label: {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .disabled(controller.isImporting)
                        .accessibilityIdentifier("preset-import")
                        .accessibilityLabel("Import Lumora or XMP presets")
                    Button { createName = ""; selectedSections = PresetSection.photographicDefaults; showingCreate = true } label: {
                        Label("Create", systemImage: "plus.circle")
                    }.accessibilityIdentifier("preset-create")
                }
                if let name = controller.lastImportedPresetName {
                    Label(String(format: String(localized: "Preset “%@” imported."), name), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.mint)
                        .accessibilityIdentifier("preset-import-success")
                }
                if controller.isImporting { AnimatedLoadingMessage("Importing preset…", compact: true) }
                if controller.isLoading { AnimatedLoadingMessage("Loading…") }
                else if controller.presets.isEmpty {
                    ContentUnavailableView("No presets", systemImage: "slider.horizontal.2.square",
                                           description: Text("Save the current settings, then apply them to other photos."))
                } else {
                    ForEach(controller.presets) { preset in
                        presetRow(preset)
                    }
                }
            }.padding(.horizontal, 18).padding(.bottom, 12)
        }
        .accessibilityIdentifier("presets-controls")
        .sheet(isPresented: $showingCreate) { createSheet }
        .alert("Rename preset", isPresented: Binding(get: { renamePreset != nil }, set: { if !$0 { renamePreset = nil } })) {
            TextField("Name", text: $renameName)
            Button("Cancel", role: .cancel) { renamePreset = nil }
            Button("Rename") {
                if let preset = renamePreset { Task { await controller.rename(preset, to: renameName) } }
                renamePreset = nil
            }.disabled(renameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Unable to manage preset", isPresented: Binding(get: { controller.error != nil }, set: { if !$0 { controller.error = nil } })) {
            Button("OK") { controller.error = nil }
        } message: { Text(controller.error ?? "") }
        .fileImporter(isPresented: $showingImporter,
                      // XMP is a dynamic UTI on iOS and some Files providers expose the
                      // same file as XML or generic data. Filtering with that dynamic UTI
                      // can make the document picker fail to present without an error.
                      // The store still validates the extension, size and file contents.
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { Task { await controller.importPreset(from: url) } }
            else if case .failure(let error) = result { controller.error = error.localizedDescription }
        }
        .fileExporter(isPresented: $showingExporter, document: exportDocument,
                      contentType: .json, defaultFilename: exportName) { result in
            if case .failure(let error) = result { controller.error = error.localizedDescription }
            exportDocument = nil
        }
    }

    private func presetRow(_ preset: Preset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preset.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(preset.sections.sorted { $0.rawValue < $1.rawValue }.map(\.title).joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button("Apply") { amountPresetID = nil; onApply(preset) }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("preset-apply-\(preset.id)")
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.45)
                        .exclusively(before: TapGesture())
                        .onEnded { gesture in
                            switch gesture {
                            case .first(true):
                                session.preparePresetAmount(preset)
                                amountPresetID = preset.id
                            case .second:
                                amountPresetID = nil
                                onApply(preset)
                            default: break
                            }
                        }
                )
                .accessibilityAction(named: Text("Adjust preset amount")) {
                    session.preparePresetAmount(preset)
                    amountPresetID = preset.id
                }
            Menu {
                Button("Rename", systemImage: "pencil") { renamePreset = preset; renameName = preset.name }
                Button("Export", systemImage: "square.and.arrow.up") { prepareExport(preset) }
                Button("Delete", systemImage: "trash", role: .destructive) { Task { await controller.delete(preset) } }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                .accessibilityLabel("Options for \(preset.name)")
        }
        if amountPresetID == preset.id && session.adjustablePresetID == preset.id {
            LinearAdjustmentControl(parameters: [
                LinearAdjustmentParameter(id: "preset-amount", title: String(localized: "Preset amount"),
                    value: session.presetPercent, range: 0...100, step: 1, precision: 0, unit: " %", resetValue: 100)
            ], selectedID: $amountParameterID,
                onBegin: { session.beginInteraction($0.title) },
                onChange: { _, value in session.setPresetPercent(value) },
                onEnd: session.finishInteraction,
                onReset: { _ in session.setPresetPercent(100) })
            if preset.sections.contains(.geometry) || preset.sections.contains(.masks) {
                Text("Crop and mask shapes are applied at full strength.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let report = preset.xmpImport {
            DisclosureGroup("XMP import details") {
                Text("XMP settings are interpreted by Lumora; rendering may differ from the source application.")
                    .font(.caption).foregroundStyle(.secondary)
                if !report.approximated.isEmpty {
                    Text(String(localized: "Adapted settings:") + " " + report.approximated.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !report.unsupported.isEmpty {
                    Text(String(localized: "Settings not imported:") + " " + report.unsupported.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.font(.caption).accessibilityIdentifier("preset-xmp-details-\(preset.id)")
        }
        }.padding(10).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }

    private var createSheet: some View {
        NavigationStack {
            List {
                Section("Name") { TextField("Preset name", text: $createName).accessibilityIdentifier("preset-name") }
                Section("Included settings") {
                    ForEach(PresetSection.allCases) { section in
                        Toggle(section.title, isOn: Binding(
                            get: { selectedSections.contains(section) },
                            set: { included in
                                if included { selectedSections.insert(section) } else { selectedSections.remove(section) }
                            }))
                        .accessibilityIdentifier("preset-section-\(section.rawValue)")
                    }
                }
            }
            .navigationTitle("New preset").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showingCreate = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let name = createName; let sections = selectedSections
                        showingCreate = false
                        Task { await controller.create(name: name, sections: sections, state: state) }
                    }
                    .disabled(createName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedSections.isEmpty)
                    .accessibilityIdentifier("preset-save")
                }
            }
        }
    }

    private func prepareExport(_ preset: Preset) {
        do {
            exportDocument = try PresetFileDocument(preset: preset)
            exportName = preset.name.replacingOccurrences(of: "/", with: "-") + ".lumorapreset"
            showingExporter = true
        } catch { controller.error = error.localizedDescription }
    }
}
