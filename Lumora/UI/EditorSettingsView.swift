import SwiftUI

struct EditorSettingsView: View {
    let session: EditorSession
    @Binding var showHistogram: Bool
    @Binding var includeMetadataInExport: Bool
    @Binding var tabOrder: String
    @Binding var hiddenTabs: String
    @Binding var sortTabsByRecentUse: Bool
    @Binding var recentTabs: String
    @State private var showAISettings = false
    private var tabs: [EditorPanel] {
        EditorTabPreferences.ordered(tabOrder, recent: sortTabsByRecentUse ? recentTabs : nil)
    }
    var body: some View {
        List {
            Section {
                Button { showAISettings = true } label: {
                    Label("AI connections", systemImage: "sparkles.rectangle.stack")
                }.accessibilityIdentifier("settings-ai")
            } header: { Text("AI") }
            Section {
                Toggle("Show histogram", isOn: $showHistogram)
                    .accessibilityIdentifier("settings-histogram")
            } header: { Text("Display") }
            Section {
                Toggle("Include metadata in exports", isOn: $includeMetadataInExport)
                    .accessibilityIdentifier("settings-export-metadata")
            } header: { Text("Export") } footer: {
                Text("Sets the default for new exports. It can still be changed for an individual export; location remains removed by default.")
            }
            Section {
                Toggle(isOn: Binding(
                    get: { session.iCloudSyncEnabled },
                    set: { enabled in Task { await session.setICloudSyncEnabled(enabled) } }
                )) {
                    Label("Sync library with iCloud Drive", systemImage: "icloud")
                }
                .disabled(session.isChangingDocumentStorage)
                .accessibilityIdentifier("settings-icloud-sync")
                HStack {
                    Label(session.iCloudSyncEnabled ? "iCloud Drive" : "On My iPhone or iPad",
                          systemImage: session.iCloudSyncEnabled ? "icloud.fill" : "iphone")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if session.isChangingDocumentStorage { AnimatedLoadingMessage("Moving library…", compact: true) }
            } header: { Text("Library") } footer: {
                Text("The Lumora folder is stored in Documents. iCloud sync is off by default; enabling it moves the library to iCloud Drive so it can appear on your other devices.")
            }
            Section {
                Toggle("Sort tabs by recent use", isOn: $sortTabsByRecentUse)
                    .accessibilityIdentifier("settings-recent-tabs")
                ForEach(tabs, id: \.self) { tab in
                    HStack {
                        Image(systemName: tab.symbol).foregroundStyle(.mint).frame(width: 24).accessibilityHidden(true)
                        if tab == .settings {
                            Text(tab.title); Spacer()
                            Text("Always visible").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(tab.title)
                            Spacer()
                            let visible = !EditorTabPreferences.hidden(hiddenTabs).contains(tab.rawValue)
                            Button {
                                var hidden = EditorTabPreferences.hidden(hiddenTabs)
                                if visible { hidden.insert(tab.rawValue) } else { hidden.remove(tab.rawValue) }
                                hiddenTabs = EditorTabPreferences.encode(hidden.sorted())
                            } label: {
                                Image(systemName: visible ? "eye" : "eye.slash")
                                    .frame(width: 44, height: 44)
                                    .foregroundStyle(visible ? .mint : .secondary)
                            }.buttonStyle(.borderless)
                                .accessibilityLabel(tab.title)
                                .accessibilityValue(visible ? String(localized: "Visible") : String(localized: "Hidden"))
                                .accessibilityIdentifier("settings-visible-\(tab.rawValue)")
                        }
                    }
                    .listRowBackground(Color.clear)
                    .moveDisabled(sortTabsByRecentUse)
                }.onMove { indices, destination in
                    var order = tabs
                    order.move(fromOffsets: indices, toOffset: destination)
                    tabOrder = EditorTabPreferences.encode(order.map(\.rawValue))
                }
            } header: { Text("Editor tabs") } footer: {
                if sortTabsByRecentUse {
                    Text("Recently opened tabs move forward. Help stays first and Settings stays last. Turn off automatic sorting to return to your manual order.")
                } else {
                    Text("Drag the handles to reorder tabs. Hiding a tab keeps its photo adjustments active. Settings stays visible so you can restore any tab.")
                }
            }
            Section {
                Button("Restore interface defaults") {
                    showHistogram = true; includeMetadataInExport = true; tabOrder = ""; hiddenTabs = ""
                    sortTabsByRecentUse = false; recentTabs = ""
                }.accessibilityIdentifier("settings-reset")
            } footer: { Text("These preferences apply to the app, not to individual photos.") }
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(.active))
        .accessibilityIdentifier("editor-settings")
        .sheet(isPresented: $showAISettings) { AISettingsView() }
    }
}
