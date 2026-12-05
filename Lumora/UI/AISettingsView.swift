import SwiftUI

/// Shared preferences for the editor tab and the Settings entry point. Keys never enter UserDefaults.
struct AISettingsView: View {
    @AppStorage("ai.provider") private var provider = AIProvider.openAI.rawValue
    @AppStorage("ai.gptModel") private var gptModel = GPTImageModel.sunburst.rawValue
    @AppStorage("ai.falModel") private var falModel = AIConfiguration.defaultFalModel
    @AppStorage("ai.customURL") private var customURL = ""
    @AppStorage("ai.customModel") private var customModel = ""
    @State private var key = ""
    @State private var hasKey = false
    @State private var message: String?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private var selected: AIProvider { AIProvider(rawValue: provider) ?? .openAI }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(AIProvider.allCases) { Text($0.title).tag($0.rawValue) }
                    }.accessibilityIdentifier("ai-provider")
                }
                if selected == .openAI {
                    Section {
                        Picker("Model", selection: $gptModel) {
                            ForEach(GPTImageModel.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        Link(destination: URL(string: "https://platform.openai.com/api-keys")!) {
                            Label("Manage OpenAI API keys", systemImage: "arrow.up.right.square")
                        }.accessibilityIdentifier("ai-openai-keys-link")
                    } header: { Text("GPT Image") } footer: {
                        Text("Uses your personal OpenAI API account and credits. A ChatGPT subscription does not configure this connection.")
                    }
                } else if selected == .fal {
                    Section {
                        TextField("Model endpoint", text: $falModel)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("ai-fal-model")
                        Button("Use FLUX.3 Image Edit") { falModel = AIConfiguration.defaultFalModel }
                        Link(destination: URL(string: "https://fal.ai/dashboard/keys")!) {
                            Label("Manage fal.ai API keys", systemImage: "arrow.up.right.square")
                        }.accessibilityIdentifier("ai-fal-keys-link")
                    } header: { Text("fal.ai") } footer: {
                        Text("FLUX.3 Image Edit is ready to use. Other fal.ai editing endpoints must accept prompt and image_urls and return images. Uses your fal.ai credits.")
                    }
                } else {
                    Section {
                        TextField("Full image editing URL", text: $customURL, prompt: Text("http://mac.local:8000/v1/images/edits"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("ai-custom-url")
                        TextField("Model identifier (optional)", text: $customModel)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("ai-custom-model")
                    } header: { Text("Custom server") } footer: {
                        Text("Enter the full endpoint of a local or remote server compatible with OpenAI image edits: multipart image, prompt, optional model; response data[0].b64_json. ComfyUI and other protocols need a compatible gateway. A local URL runs the model on that server, not on this iPhone. Use HTTPS, or HTTP on your trusted local network.")
                    }
                }
                Section {
                    if hasKey { Label("API key saved on this device", systemImage: "checkmark.shield") }
                    SecureField(LocalizedStringKey(hasKey ? "Replace API key" : "API key"), text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("ai-api-key")
                    Button("Save API key") {
                        do {
                            try AIKeyStore.save(key, for: selected)
                            key = ""; hasKey = true; error = nil
                            message = String(localized: "API key saved on this device")
                        } catch { self.error = error.localizedDescription }
                    }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("ai-save-key")
                    if hasKey {
                        Button("Remove API key", role: .destructive) {
                            do { try AIKeyStore.remove(selected); key = ""; hasKey = false; message = nil }
                            catch { self.error = error.localizedDescription }
                        }.accessibilityIdentifier("ai-remove-key")
                    }
                } header: { Text("Connection") } footer: {
                    Text(LocalizedStringKey(selected == .custom
                         ? "The key is optional for local servers. Each provider has a separate key stored in the device keychain; it is not synced to iCloud. The custom server receives only its own key."
                         : "Enter your own key. It is stored in the device keychain and is not synced to iCloud or included in exports. Keys are never shared between providers."))
                }
                if let error { Section { Text(error).foregroundStyle(.orange) } }
                else if let message { Section { Text(message).foregroundStyle(.secondary) } }
                Section {
                    Text("After you confirm, Lumora sends the current photo and your instruction to the selected service. The copy is limited to 2048 pixels on its longest edge, without metadata. Review the result, then choose whether to modify the current photo or create a new image. Your imported original is preserved.")
                } header: { Text("Photos and privacy") }
            }
            .navigationTitle("AI settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(.mint).preferredColorScheme(.dark)
        .onAppear(perform: refreshKeyStatus)
        .onChange(of: provider) { _, _ in key = ""; message = nil; error = nil; refreshKeyStatus() }
    }

    private func refreshKeyStatus() {
        do { hasKey = try AIKeyStore.read(selected)?.isEmpty == false }
        catch { hasKey = false; self.error = error.localizedDescription }
    }
}
