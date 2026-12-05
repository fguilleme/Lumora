import SwiftUI

struct AIImageView: View {
    private struct PendingSend {
        let documentID: UUID
        let request: ExportRequest
        let prompt: String
        let configuration: AIConfiguration
        let endpoint: URL

        var recipient: String {
            configuration.provider == .custom
                ? (endpoint.host ?? configuration.provider.title)
                : configuration.provider.title
        }

        var destination: String {
            configuration.provider == .custom ? endpoint.absoluteString : (endpoint.host ?? recipient)
        }
    }

    let session: EditorSession
    @Bindable var controller: AIImageController
    @State private var library = AIPromptLibrary()
    @State private var showSettings = false
    @State private var showPrompts = false
    @State private var showSavePrompt = false
    @State private var pendingSend: PendingSend?
    @State private var promptName = ""
    @State private var showResult = false
    @AppStorage("ai.provider") private var providerRaw = AIProvider.openAI.rawValue
    @AppStorage("ai.gptModel") private var gptModelRaw = GPTImageModel.sunburst.rawValue
    @AppStorage("ai.falModel") private var falModel = AIConfiguration.defaultFalModel
    @AppStorage("ai.customURL") private var customURL = ""
    @AppStorage("ai.customModel") private var customModel = ""
    @FocusState private var editingPrompt: Bool
    private var trimmedPrompt: String { controller.prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validPrompt: Bool {
        !trimmedPrompt.isEmpty && controller.prompt.count <= 32_000
    }
    private var configuration: AIConfiguration {
        AIConfiguration(provider: AIProvider(rawValue: providerRaw) ?? .openAI,
                        gptModel: GPTImageModel(rawValue: gptModelRaw) ?? .sunburst,
                        falModel: falModel, customURL: customURL, customModel: customModel)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        providerPicker.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        promptTools
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        providerPicker
                        HStack { Spacer(minLength: 0); promptTools }
                    }
                }
                TextField("Describe the change…", text: $controller.prompt, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.plain)
                    .padding(10).background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .focused($editingPrompt).disabled(controller.isBusy)
                    .accessibilityLabel("AI instruction").accessibilityIdentifier("ai-prompt")
                ViewThatFits(in: .horizontal) {
                    HStack {
                        savePromptButton.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 6)
                        generateButton.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        savePromptButton
                        HStack { Spacer(minLength: 0); generateButton }
                    }
                }
                if controller.isBusy {
                    HStack {
                        AnimatedLoadingMessage(controller.stage, compact: true)
                        if let startedAt = controller.customRequestStartedAt {
                            Text(startedAt, style: .timer)
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                else if controller.result != nil {
                    HStack {
                        Button("Review result") { showResult = true }.frame(minHeight: 44)
                            .accessibilityIdentifier("ai-review")
                        Spacer()
                        Button("Discard", role: .destructive) { controller.discard() }.frame(minHeight: 44)
                    }
                }
                if let parameters = session.activeAIParameters {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: parameters.prompt)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("ai-used-prompt")
                            LabeledContent("Provider") { Text(parameters.providerTitle) }
                            if let model = parameters.model {
                                LabeledContent("Model") {
                                    Text(verbatim: model)
                                        .accessibilityIdentifier("ai-used-model")
                                }
                            }
                        }
                        .font(.callout)
                        .padding(.top, 6)
                    } label: {
                        Label("Used instruction", systemImage: "doc.text")
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("ai-used-instruction")
                    }
                }
                if let error = controller.error { Text(error).font(.caption).foregroundStyle(.orange) }
                if controller.prompt.count > 32_000 { Text(AIImageError.invalidPrompt.localizedDescription).font(.caption).foregroundStyle(.orange) }
                if let notice = controller.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                Text("After you confirm, Lumora sends a copy of the photo and your instruction to \(configuration.destination).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if configuration.provider != .custom {
                    Text("Uses your API credits. The original is kept.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 12).padding(.bottom, 8)
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { editingPrompt = false } } }
        .sheet(isPresented: $showSettings) { AISettingsView() }
        .sheet(isPresented: $showPrompts) { promptSheet }
        .sheet(isPresented: $showResult) {
            AIResultView(session: session, controller: controller)
        }
        .alert("Save instruction", isPresented: $showSavePrompt) {
            TextField("Name", text: $promptName)
            Button("Save") { library.save(name: promptName, text: controller.prompt) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Send photo and instruction?", isPresented: Binding(
            get: { pendingSend != nil },
            set: { if !$0 { pendingSend = nil } }
        ), presenting: pendingSend) { pending in
            Button("Send to \(pending.recipient)") { send(pending) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("Lumora will send a rendered copy of your photo and your instruction to \(pending.destination) to generate an edited image. The service’s data retention policy applies.")
        }
        .onChange(of: controller.resultURL) { _, url in if url != nil { showResult = true } }
    }

    private var providerPicker: some View {
        Picker("Provider", selection: $providerRaw) {
            ForEach(AIProvider.allCases) { Text($0.title).tag($0.rawValue) }
        }.pickerStyle(.menu).lineLimit(1).disabled(controller.isBusy)
    }

    private var promptTools: some View {
        HStack(spacing: 0) {
            Button { showPrompts = true; editingPrompt = false } label: {
                Image(systemName: "text.book.closed").frame(width: 44, height: 44)
            }.accessibilityLabel("Saved instructions").accessibilityIdentifier("ai-saved-prompts")
            Button { showSettings = true; editingPrompt = false } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 44)
            }.accessibilityLabel("AI settings").accessibilityIdentifier("ai-settings")
        }
    }

    private var savePromptButton: some View {
        Button {
            promptName = String(controller.prompt.prefix(60)); showSavePrompt = true
        } label: {
            Label("Save instruction", systemImage: "bookmark")
                .font(.caption).frame(minHeight: 44).contentShape(Rectangle())
        }.disabled(!validPrompt).accessibilityIdentifier("ai-save-prompt")
    }

    @ViewBuilder private var generateButton: some View {
        if controller.isBusy {
            Button("Cancel", role: .cancel) { controller.cancel() }.frame(minHeight: 44)
        } else {
            Button(action: prepareSend) { Label("Generate", systemImage: "sparkles").lineLimit(1) }
                .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 10))
                .tint(.mint).foregroundStyle(.black)
                .disabled(!validPrompt || session.isImporting)
                .accessibilityIdentifier("ai-generate")
        }
    }

    private func prepareSend() {
        editingPrompt = false
        guard validPrompt, !session.isImporting, let documentID = session.document?.id else { return }
        let configuration = configuration
        do {
            let endpoint = try configuration.endpoint
            guard let request = session.exportRequest() else { return }
            controller.error = nil
            pendingSend = PendingSend(documentID: documentID, request: request, prompt: trimmedPrompt,
                                      configuration: configuration, endpoint: endpoint)
        } catch { controller.error = error.localizedDescription }
    }

    private func send(_ pending: PendingSend) {
        pendingSend = nil
        guard !session.isImporting, session.document?.id == pending.documentID,
              configuration == pending.configuration, trimmedPrompt == pending.prompt,
              let current = session.exportRequest(), current.sourceURL == pending.request.sourceURL,
              current.state == pending.request.state else {
            controller.error = String(localized: "The photo, instruction, or destination changed. Tap Generate again to confirm.")
            return
        }
        controller.start(pending.request, prompt: pending.prompt, engine: session.exportEngine,
                         configuration: pending.configuration)
    }

    private var promptSheet: some View {
        NavigationStack {
            List {
                if library.prompts.isEmpty {
                    ContentUnavailableView("No saved instructions", systemImage: "text.book.closed",
                                           description: Text("Write an instruction, then tap Save instruction to reuse it later."))
                }
                ForEach(library.prompts) { prompt in
                    Button {
                        controller.prompt = prompt.text; showPrompts = false
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(prompt.name).foregroundStyle(.primary)
                            Text(prompt.text).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }.padding(.vertical, 4)
                    }.disabled(controller.isBusy)
                        .swipeActions { Button("Delete", role: .destructive) { library.remove(prompt.id) } }
                }
            }.navigationTitle("Saved instructions")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPrompts = false } } }
        }.preferredColorScheme(.dark)
    }
}

private struct AIResultView: View {
    let session: EditorSession
    @Bindable var controller: AIImageController
    @State private var before = false
    @State private var saving = false
    @State private var modifyCurrent = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Preview", selection: $before) {
                    Text("Before").tag(true); Text("AI result").tag(false)
                }.pickerStyle(.segmented).padding(.horizontal)
                if let image = before ? controller.reference : controller.result {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { Spacer() }
                Text("Review the whole image. AI may also change areas you did not mention.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                Picker("Save result", selection: $modifyCurrent) {
                    Text("New image").tag(false)
                    Text("Current photo").tag(true)
                }.pickerStyle(.segmented).padding(.horizontal).disabled(saving)
                    .accessibilityIdentifier("ai-result-destination")
                if modifyCurrent {
                    Text("The AI result includes the current adjustments. Apply it to this photo; Undo restores the previous image and settings.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                }
                if let saveError { Text(saveError).font(.caption).foregroundStyle(.orange).padding(.horizontal) }
                if saving { AnimatedLoadingMessage("Saving AI copy…", compact: true) }
                Button(LocalizedStringKey(modifyCurrent ? "Apply to current photo" : "Save as new photo")) {
                    guard let url = controller.resultURL, let parameters = controller.resultParameters else { return }
                    saving = true; saveError = nil
                    Task {
                        let succeeded: Bool
                        if modifyCurrent, let source = controller.sourceURL, let state = controller.sourceState {
                            succeeded = await session.applyAIImage(at: url, parameters: parameters,
                                                                   expectedSource: source, expectedState: state)
                        } else {
                            let previous = session.document?.id
                            await session.importPhoto(at: url, originalAIParameters: parameters)
                            succeeded = session.document?.id != previous
                        }
                        saving = false
                        if succeeded { controller.discard(); dismiss() }
                        else { saveError = session.error; session.error = nil }
                    }
                }.buttonStyle(.borderedProminent).disabled(saving)
                    .accessibilityIdentifier(modifyCurrent ? "ai-apply-edit" : "ai-save-copy").padding(.bottom)
            }
            .navigationTitle("AI result").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(saving) } }
            .interactiveDismissDisabled(saving)
        }.preferredColorScheme(.dark)
    }
}
