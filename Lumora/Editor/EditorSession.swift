import Foundation
import Observation
import CoreGraphics

@MainActor @Observable
final class EditorSession {
    private(set) var state = EditState()
    private(set) var history = HistoryManager()
    private(set) var document: PhotoDocument?
    private(set) var result: RenderResult?
    enum PhotoOpening { case original, withDepth }
    private(set) var photoOpening: PhotoOpening?
    var isImporting: Bool { photoOpening != nil }
    private(set) var isRendering = false
    private(set) var isGeneratingMask = false
    @ObservationIgnored private var maskRequest = 0
    var similaritySamplerID: UUID?
    var similaritySampling: Bool {
        guard let component = selectedMaskComponent, case .similarity(let mask) = component.shape else { return false }
        return mask.distancePNG.isEmpty || similaritySamplerID == component.id
    }
    func toggleSimilaritySampling() {
        finishInteraction()
        similaritySamplerID = similaritySamplerID == selectedMaskComponentID ? nil : selectedMaskComponentID
    }
    func setSimilarityConnected(_ connected: Bool) {
        finishInteraction()
        guard let component = selectedMaskComponent, case .similarity(var mask) = component.shape,
              mask.connected != connected else { return }
        mask.connected = connected
        setSelectedMaskShape(.similarity(mask))
    }
    func sampleSimilarity(_ point: MaskPoint) async {
        finishInteraction()
        guard !isGeneratingMask, let image = result?.image, let documentID = document?.id,
              let component = selectedMaskComponent, case .similarity(let mask) = component.shape else { return }
        maskRequest &+= 1
        let token = maskRequest
        isGeneratingMask = true
        let sampledGeometry = state.effectiveGeometry
        defer { if token == maskRequest { isGeneratingMask = false } }
        do {
            var displayedMask = mask
            if let map = selectedMaskGeometry, !map.unchanged {
                let center = map.display(mask.influence.center)
                let edgeX = map.display(MaskPoint(x: mask.influence.center.x + mask.influence.radiusX, y: mask.influence.center.y))
                let edgeY = map.display(MaskPoint(x: mask.influence.center.x, y: mask.influence.center.y + mask.influence.radiusY))
                displayedMask.influence.radiusX = hypot(edgeX.x - center.x, edgeY.x - center.x)
                displayedMask.influence.radiusY = hypot(edgeX.y - center.y, edgeY.y - center.y)
            }
            let samplingMask = displayedMask
            let sampled = try await Task.detached(priority: .userInitiated) {
                try SimilarityMaskEngine.sample(point, image: image, mask: samplingMask)
            }.value
            guard token == maskRequest, document?.id == documentID, selectedMaskComponent == component,
                  state.effectiveGeometry == sampledGeometry else { return }
            finishInteraction()
            history.begin("Sample color", state: state)
            if let (layer, index) = selectedComponentIndex {
                state.masks[layer].components[index].geometry = sampledGeometry
            }
            setSelectedMaskShape(.similarity(sampled))
            similaritySamplerID = nil
        } catch { if token == maskRequest { self.error = error.localizedDescription } }
    }
    private(set) var isAnalyzingGeometry = false
    private(set) var beautyFaceCount: Int?
    private(set) var isAnalyzingBeauty = false
    #if DEBUG
    private(set) var beautyDebugMasks: BeautyMasks?
    #else
    var beautyDebugMasks: BeautyMasks? { nil }
    #endif
    var healingActive = false
    var healingPaintZone = false
    var healingEraseZone = false
    var healingBrushRadius = 0.006
    var eraserBrushDiameter = 44.0
    enum EraserMode: String, CaseIterable { case object, brush }
    static var supportsEraserObjectMode: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }
    private(set) var eraserMode: EraserMode = EditorSession.supportsEraserObjectMode ? .object : .brush
    private(set) var pendingEraserObject: ManualBlemishCorrection?
    @ObservationIgnored private let eraserObjectDetector = EraserObjectDetector()
    #if DEBUG
    var inpaintingDiagnosticsEnabled = false
    private(set) var lastInpaintingDiagnostics: URL?
    #endif
    private func startInpaintingDiagnostics() -> InpaintingDiagnostics? {
        #if DEBUG
        if inpaintingDiagnosticsEnabled { return InpaintingDiagnostics() }
        #endif
        return nil
    }

    private func finishInpaintingDiagnostics(_ diagnostics: InpaintingDiagnostics?) {
        #if DEBUG
        if let result = diagnostics?.finish() { lastInpaintingDiagnostics = result }
        #endif
    }
    var eraserObjectMode: Bool { healingGeneral && eraserMode == .object }
    var healingProgressTitle: String {
        if pendingEraserObject != nil { return String(localized: "Reconstructing background…") }
        if eraserObjectMode { return String(localized: "Selecting object…") }
        return String(localized: "Preparing correction…")
    }
    func setEraserMode(_ mode: EraserMode) {
        guard Self.supportsEraserObjectMode, eraserMode != mode else { return }
        let reopen = healingActive && healingGeneral
        if reopen { closeHealing() }
        eraserMode = mode
        if reopen { toggleHealing(general: true) }
    }
    var healingViewportSize = CGSize.zero
    func healingDiameter(_ correction: ManualBlemishCorrection) -> Double {
        healingGeometry?.brushDiameter(radius: correction.targetRadius, at: correction.targetCenter,
                                      viewport: healingViewportSize) ?? eraserBrushDiameter
    }
    func resizeEraser(_ id: UUID, diameter: Double) {
        guard let correction = healingCorrections.first(where: { $0.id == id }), let map = healingGeometry else { return }
        let radius = map.brushRadius(diameter: diameter, at: map.display(correction.targetCenter), viewport: healingViewportSize)
        changeHealing(id) { $0.resizeTarget(to: radius) }
    }
    private(set) var healingGeneral = false
    var repairModelInstalled: Bool { RepairModelDownload.shared.state == .installed }
    var healingCorrections: [ManualBlemishCorrection] {
        get { healingGeneral ? state.repairs.map(\.correction) : state.beauty.corrections }
        set {
            if healingGeneral {
                state.repairs = newValue.map { correction in
                    if var repair = state.repairs.first(where: { $0.id == correction.id }) {
                        var comparable = repair.correction
                        comparable.strength = correction.strength
                        comparable.enabled = correction.enabled
                        comparable.repairExposure = correction.repairExposure
                        if comparable == correction {
                            repair.correction = correction
                            return repair
                        }
                    }
                    return ImageRepair(correction: correction, usesInpainting:
                        correction.manualSource != true && ImageRepair.needsInpainting(correction))
                }
            } else { state.beauty.corrections = newValue }
        }
    }
    private var healingDrawing = false
    var selectedHealingID: UUID?
    private(set) var beautyAnalysisError: String?
    private(set) var healingPreparing = false
    private(set) var healingAnalysis: ManualHealingAnalysis?
    private(set) var healingCandidates: [HealingCandidate] = []
    private(set) var healingNotice: String?
    @ObservationIgnored private var healingTask: Task<Void, Never>?
    @ObservationIgnored private var healingToken = 0
    @ObservationIgnored private var healingPreparedState: EditState?
    private var healingInputState: EditState {
        var value = state
        if healingGeneral { value.repairs = [] } else { value.beauty = BeautyState() }
        return value
    }
    var selectedHealing: ManualBlemishCorrection? {
        healingCorrections.first { $0.id == selectedHealingID }
    }
    var healingGeometry: HealingGeometry? {
        guard let result else { return nil }
        // RAW nativeSize and ImageIO metadata describe sensor orientation. The
        // correction coordinates, however, live in the orientation-applied
        // image used by the renderer. Using sensor dimensions here stretched a
        // circular guide by the squared aspect ratio on portrait RAW files.
        return HealingGeometry(
            size: CGSize(width: result.original.width, height: result.original.height),
            settings: state.effectiveGeometry)
    }
    func closeHealing() {
        finishInteraction(); healingToken &+= 1; healingTask?.cancel()
        healingActive = false; healingPaintZone = false; healingDrawing = false; healingPreparing = false; healingAnalysis = nil
        pendingEraserObject = nil; selectedHealingID = nil; healingCandidates = []; healingNotice = nil
    }
    func toggleHealing(general: Bool = false) {
        if healingActive { closeHealing(); return }
        guard let sourceURL, let id = document?.id else { return }
        healingGeneral = general
        healingActive = true; showingOriginal = false
        selectedHealingID = healingCorrections.last?.id
        if eraserObjectMode { return }
        healingPreparing = true
        healingToken &+= 1; let token = healingToken, snapshot = state
        let inputSnapshot = healingInputState
        healingTask = Task {
            defer {
                if token == healingToken {
                    healingPreparing = false
                    if general { refreshGeneratedRepair() }
                }
            }
            do {
                let data = general ? try await engine.prepareImageRepair(url: sourceURL, state: snapshot)
                    : try await engine.prepareManualHealing(url: sourceURL, state: snapshot)
                guard !Task.isCancelled, healingActive, token == healingToken, document?.id == id,
                      healingInputState == inputSnapshot else { return }
                healingPreparedState = inputSnapshot
                healingAnalysis = data
                if !general && data.faceWidthFraction == 0 { healingNotice = String(localized: "No face detected") }
            } catch is CancellationError {} catch {
                if token == healingToken {
                    healingNotice = general ? error.localizedDescription : String(localized: "Face analysis unavailable")
                }
            }
        }
    }
    func healingTap(_ visible: MaskPoint) {
        guard let map = healingGeometry, !healingPreparing, let id = document?.id else { return }
        let point = map.canonical(visible)
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        if eraserObjectMode {
            eraseObject(at: point, documentID: id)
            return
        }
        let existing = healingCorrections
        if let hit = existing.reversed().first(where: {
            hypot((point.x-$0.targetCenter.x)*map.inputSize.width,(point.y-$0.targetCenter.y)*map.inputSize.height)
                <= $0.targetRadius*min(map.inputSize.width,map.inputSize.height)*1.4
        }) { selectedHealingID = hit.id; return }
        guard let data = healingAnalysis else { return }
        guard healingPreparedState == healingInputState else {
            let general = healingGeneral
            closeHealing(); toggleHealing(general: general); return
        }
        healingPreparing = true; healingNotice = nil
        healingToken &+= 1; let token = healingToken, snapshot = state
        let general = healingGeneral
        let radius = general ? map.brushRadius(diameter: eraserBrushDiameter, at: visible, viewport: healingViewportSize) : healingBrushRadius
        healingTask = Task {
            defer { if token == healingToken { healingPreparing = false } }
            do {
                let worker = Task.detached {
                    general ? try data.proposeRepair(at: point, radius: radius, existing: existing)
                        : try data.propose(at: point, existing: existing)
                }
                let proposal = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled, token == healingToken, healingActive, document?.id == id,
                      state == snapshot else { return }
                guard let proposal else {
                    healingNotice = general ? String(localized: "No suitable source found. Try a smaller area.")
                        : String(localized: "No safe skin source here. Try a nearby skin area.")
                    return
                }
                var repair: ImageRepair?
                if general {
                    let needsModel = ImageRepair.needsInpainting(proposal.correction) || proposal.correction.confidence < 0.35
                    if needsModel {
                        guard let sourceURL else { return }
                        let diagnostics = startInpaintingDiagnostics()
                        defer { finishInpaintingDiagnostics(diagnostics) }
                        repair = try await engine.generateRepair(url: sourceURL, state: snapshot,
                                                                 correction: proposal.correction, diagnostics: diagnostics)
                    } else { repair = ImageRepair(correction: proposal.correction) }
                    guard !Task.isCancelled, token == healingToken, document?.id == id, state == snapshot else { return }
                }
                finishInteraction(); history.begin(String(localized: "Correction"), state: state)
                if let repair { state.repairs.append(repair) }
                else { state.beauty.corrections.append(proposal.correction) }
                selectedHealingID = proposal.correction.id; healingCandidates = proposal.candidates
                history.commit(state); persist(); requestRender(.high)
            } catch is CancellationError {} catch {
                if token == healingToken { healingNotice = error.localizedDescription }
            }
        }
    }
    private func eraseObject(at point: MaskPoint, documentID: UUID) {
        guard let sourceURL else { return }
        guard repairModelInstalled else {
            healingNotice = InpaintingError.modelMissing.localizedDescription
            return
        }
        healingPreparing = true
        healingNotice = nil
        healingToken &+= 1
        let token = healingToken, snapshot = state
        let diagnostics = startInpaintingDiagnostics()
        healingTask = Task {
            defer {
                finishInpaintingDiagnostics(diagnostics)
                if token == healingToken {
                    pendingEraserObject = nil
                    healingPreparing = false
                }
            }
            do {
                let selectionSource = ContinuousClock.now
                let image = try await engine.prepareEraserObjectImage(url: sourceURL, state: snapshot)
                diagnostics?.phase("selectionSourcePreparation", since: selectionSource)
                guard token == healingToken, document?.id == documentID, state == snapshot else { return }
                let segmentation = ContinuousClock.now
                let mask = try await eraserObjectDetector.detect(at: point, in: image, diagnostics: diagnostics)
                diagnostics?.phase("segmentation", since: segmentation)
                try Task.checkCancellation()
                guard token == healingToken, document?.id == documentID, state == snapshot else { return }
                guard let mask else {
                    healingNotice = String(localized: "No object found here. Use Brush for small details.")
                    return
                }
                var correction = ManualBlemishCorrection(targetCenter: point, targetRadius: 0.01, sourceCenter: point)
                correction.generalRepair = true
                correction.version = 3
                correction.objectMask = mask
                pendingEraserObject = correction
                let repair = try await engine.generateRepair(url: sourceURL, state: snapshot, correction: correction,
                                                             diagnostics: diagnostics)
                try Task.checkCancellation()
                guard token == healingToken, document?.id == documentID, state == snapshot else { return }
                history.begin(String(localized: "Remove object"), state: state)
                state.repairs.append(repair)
                selectedHealingID = correction.id
                healingCandidates = []
                history.commit(state); persist(); requestRender(.high)
            } catch is CancellationError {} catch {
                if token == healingToken { healingNotice = error.localizedDescription }
            }
        }
    }
    func moveHealing(_ id: UUID, source: Bool, visible: MaskPoint) {
        guard let map = healingGeometry, healingCorrections.first(where: { $0.id == id })?.objectMask == nil else { return }
        let point = map.canonical(visible).validated
        changeHealing(id) { c in
            if source { c.sourceCenter = point; c.confidence = 0; c.manualSource = true } else { c.moveTarget(to:point) }
        }
    }
    func changeHealing(_ id: UUID, update: (inout ManualBlemishCorrection) -> Void) {
        guard let index = healingCorrections.firstIndex(where: { $0.id == id }) else { return }
        if !interacting { history.begin(String(localized: "Correction"), state: state) }
        var corrections = healingCorrections
        update(&corrections[index])
        corrections[index] = corrections[index].validated
        healingCorrections = corrections
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func paintHealing(_ visible: MaskPoint) {
        guard healingActive, healingPaintZone, let map=healingGeometry, let c=selectedHealing else {return}
        let point=map.canonical(visible)
        guard (0...1).contains(point.x), (0...1).contains(point.y) else {return}
        let radius = healingGeneral ? map.brushRadius(diameter: eraserBrushDiameter, at: visible,
                                                     viewport: healingViewportSize) : healingBrushRadius
        if !healingDrawing {
            guard (c.targetStrokes?.count ?? 0)<128 else {return}
            if healingGeneral, healingPreparing, pendingEraserObject == nil {
                healingToken &+= 1
                healingTask?.cancel()
                healingPreparing = false
            }
            beginInteraction(String(localized:"Target area"));healingDrawing=true
            changeHealing(c.id) { value in
                if value.targetStrokes == nil {value.targetStrokes=[]}
                value.targetStrokes?.append(.init(points:[point],radius:radius,erase:healingEraseZone))
            }
        } else {
            changeHealing(c.id) { value in
                guard let index=value.targetStrokes?.indices.last,
                      let last=value.targetStrokes?[index].points.last,
                      (value.targetStrokes?[index].points.count ?? 0)<4096 else {return}
                let distance=hypot((point.x-last.x)*map.inputSize.width,(point.y-last.y)*map.inputSize.height)
                if distance>max(0.5,radius*min(map.inputSize.width,map.inputSize.height)*0.15) {
                    value.targetStrokes?[index].points.append(point)
                }
            }
        }
    }
    func endHealingStroke() {
        healingDrawing = false
        finishInteraction()
        refreshGeneratedRepair()
    }
    func deleteHealing(all: Bool = false) {
        healingDrawing=false; healingPaintZone=false
        finishInteraction(); history.begin(String(localized: "Delete correction"), state: state)
        if all { healingCorrections = [] }
        else { healingCorrections.removeAll { $0.id == selectedHealingID } }
        selectedHealingID = nil; history.commit(state); persist(); requestRender(.high)
    }

    var canUndoEraserEdit: Bool {
        guard let last = history.undoStack.last, last.before.repairs != last.after.repairs else { return false }
        var before = last.before
        before.repairs = last.after.repairs
        return before == last.after
    }

    func undoEraserEdit() {
        finishInteraction()
        guard canUndoEraserEdit else { return }
        undo()
        if healingGeneral, selectedHealing == nil {
            selectedHealingID = nil
            healingCandidates = []
        }
    }

    func repairModelDidInstall() {
        healingNotice = nil
        refreshGeneratedRepair()
    }

    func refreshGeneratedRepair() {
        guard healingGeneral, !healingPreparing, let correction = selectedHealing, let sourceURL,
              let repair = state.repairs.first(where: { $0.id == correction.id }),
              repair.usesInpainting, repair.patchPNG == nil else { return }
        healingPreparing = true
        healingToken &+= 1
        let token = healingToken, snapshot = state, documentID = document?.id
        let diagnostics = startInpaintingDiagnostics()
        healingTask = Task {
            defer {
                finishInpaintingDiagnostics(diagnostics)
                if token == healingToken { healingPreparing = false }
            }
            do {
                let generated = try await engine.generateRepair(url: sourceURL, state: snapshot, correction: correction,
                                                                diagnostics: diagnostics)
                guard token == healingToken, !Task.isCancelled, document?.id == documentID, state == snapshot,
                      let index = state.repairs.firstIndex(where: { $0.id == correction.id }) else { return }
                state.repairs[index] = generated
                history.completeDerivedResult(from: snapshot, to: state)
                persist(); requestRender(.high)
            } catch is CancellationError { } catch {
                if token == healingToken { healingNotice = error.localizedDescription }
            }
        }
    }

    func finishHealingInteraction() {
        finishInteraction()
        refreshGeneratedRepair()
    }

    private(set) var libraryDocuments: [LibraryDocument] = []
    private(set) var libraryFolders: [LibraryFolder] = []
    private(set) var libraryTags: [LibraryTag] = []
    private(set) var isLoadingLibrary = false
    private(set) var iCloudSyncEnabled = UserDefaults.standard.bool(forKey: DocumentStorage.iCloudEnabledKey)
    private(set) var isChangingDocumentStorage = false
    private(set) var generation = 0
    var error: String?
    var showingOriginal = false
    var bypassCreative = false
    var selectedMaskID: UUID?
    var selectedMaskComponentID: UUID?
    var brushMode = BrushMode.paint
    @ObservationIgnored private let engine = RenderEngine()
    @ObservationIgnored private let store:DocumentStore = {
        #if DEBUG
        if CommandLine.arguments.contains("--xmp-highlight-validation") { return DocumentStore(root: URL.temporaryDirectory.appendingPathComponent("XMPHighlightValidation")) }
        if CommandLine.arguments.contains("--relight-ui-validation") { return DocumentStore(root:URL.temporaryDirectory.appendingPathComponent("RelightUIValidation")) }
        if CommandLine.arguments.contains("--depth-ui-validation") { return DocumentStore(root:URL.temporaryDirectory.appendingPathComponent("DepthUIValidation")) }
        if CommandLine.arguments.contains("--glow-ui-validation") { return DocumentStore(root:URL.temporaryDirectory.appendingPathComponent("GlowUIValidation")) }
        if CommandLine.arguments.contains("--raw-ui-validation") { return DocumentStore(root:URL.temporaryDirectory.appendingPathComponent("ThirdPartyRAWValidation")) }
        if CommandLine.arguments.contains("--app-store-image") || CommandLine.arguments.contains("--app-store-library") { return DocumentStore(root: URL.temporaryDirectory.appendingPathComponent("AppStoreScreenshots")) }
        if CommandLine.arguments.contains("--app-store-raw") { return DocumentStore(root: URL.temporaryDirectory.appendingPathComponent("AppStoreRAW")) }
        #endif
        return DocumentStore()
    }()
    @ObservationIgnored private let maskGenerator = MaskGenerator()
    @ObservationIgnored private let geometryAnalyzer = GeometryAnalyzer()
    @ObservationIgnored private var maskEditingPreview = false
    @ObservationIgnored private var deferredMaskRender = false
    @ObservationIgnored private var previewScheduler: LatestRenderScheduler<PreviewRenderRequest, RenderResult>?

    @ObservationIgnored private var originalSourceURL: URL?
    @ObservationIgnored private var originalPreview: CGImage?
    private var sourceURL: URL? {
        guard let originalSourceURL else { return nil }
        return state.aiImage?.url(relativeTo: originalSourceURL) ?? originalSourceURL
    }
    var originalURL: URL? { originalSourceURL }
    var editingURL: URL? { sourceURL }
    var activeAIParameters: AIImageParameters? {
        if let revision = state.aiImage { return revision.parameters }
        return document?.originalAIParameters
    }
    /// UI comparison only: processing geometry must keep using the active raster's dimensions.
    var comparisonImage: CGImage? { state.aiImage == nil ? nil : originalPreview }
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var importGeneration = 0
    @ObservationIgnored private var interacting = false
    @ObservationIgnored private var didRestore = false

    private(set) var isAnalyzingAuto = false
    @ObservationIgnored private var autoRequest = 0
    @ObservationIgnored private var beautyRequest = 0

    var coreImageAutoApplied: Bool { state.coreImageAuto != nil }

    func setICloudSyncEnabled(_ enabled: Bool) async {
        guard enabled != iCloudSyncEnabled, !isChangingDocumentStorage else { return }
        isChangingDocumentStorage = true
        defer { isChangingDocumentStorage = false }
        do {
            finishInteraction()
            if var current = document {
                current.state = state
                revision += 1
                try await store.save(current, revision: revision)
                document = current
            }

            let source = await store.rootURL()
            let destination = enabled ? try DocumentStorage.iCloudRoot() : DocumentStorage.localRoot
            try await Task.detached {
                try DocumentStorage.moveLibrary(from: source, into: destination)
            }.value
            try await store.switchRoot(to: destination)
            UserDefaults.standard.set(enabled, forKey: DocumentStorage.iCloudEnabledKey)
            iCloudSyncEnabled = enabled

            let currentID = document?.id
            await loadLibrary()
            if let currentID {
                importGeneration += 1
                let token = importGeneration
                let saved = try await store.load(currentID)
                try await activate(saved, token: token)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func applyCoreImageAuto() async {
        finishInteraction()
        guard let url = sourceURL, let documentID = document?.id, selectedMaskID == nil else { return }
        autoRequest += 1
        let token = autoRequest, snapshot = state, importToken = importGeneration
        isAnalyzingAuto = true
        defer { if token == autoRequest { isAnalyzingAuto = false } }
        do {
            let (capture, _, _) = try await engine.captureCoreImageAuto(url: url, state: snapshot)
            guard token == autoRequest, importToken == importGeneration,
                  document?.id == documentID, sourceURL == url,
                  state.optics == snapshot.optics, state.effectiveGeometry == snapshot.effectiveGeometry,
                  state.suspendedSections.contains(.optics) == snapshot.suspendedSections.contains(.optics),
                  selectedMaskID == nil,
                  !Task.isCancelled else { return }
            history.begin("Core Image Auto", state: state)
            state.coreImageAuto = capture.state
            history.commit(state); persist(); requestRender(.high)
        } catch is CancellationError { }
        catch { if token == autoRequest, document?.id == documentID { self.error = error.localizedDescription } }
    }

    func resetCoreImageAuto() {
        finishInteraction()
        guard state.coreImageAuto != nil else { return }
        autoRequest &+= 1
        history.begin("Reset Auto", state: state)
        state.coreImageAuto = nil
        history.commit(state); persist(); requestRender(.high)
    }

    func restore() async {
        guard !didRestore else { return }
        didRestore = true
        #if DEBUG
        if CommandLine.arguments.contains("--xmp-highlight-validation") {
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            await importPhoto(at: directory.appendingPathComponent("XMPValidationInput.png"))
            do { applyPreset(try XMPPresetImporter.read(directory.appendingPathComponent("XMPValidation.xmp")).makePreset()) }
            catch { self.error = error.localizedDescription }
            return
        }
        if CommandLine.arguments.contains("--relight-ui-validation") {
            await importPhoto(at:FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("RelightUIInput.png"))
            return
        }
        if CommandLine.arguments.contains("--depth-ui-validation") {
            await importPhoto(at:FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("DepthLensInput.png"))
            return
        }
        if CommandLine.arguments.contains("--glow-ui-validation") {
            await importPhoto(at:FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("GlowValidationInput.png"))
            return
        }
        if CommandLine.arguments.contains("--raw-ui-validation") {
            await importPhoto(at: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ThirdPartyRAWInput.dng"))
            return
        }
        if let option = CommandLine.arguments.firstIndex(of: "--app-store-image"),
           CommandLine.arguments.indices.contains(option + 1) {
            await importPhoto(at: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(CommandLine.arguments[option + 1]))
            configureAppStoreDemoIfNeeded()
            return
        }
        if CommandLine.arguments.contains("--app-store-raw") {
            await importPhoto(at: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AppStoreEXIF.CR2"))
            return
        }
        #endif
        let token = importGeneration
        do {
            await loadLibrary()
            if let saved = try await store.restore(), token == importGeneration {
                photoOpening = .original
                defer { if token == importGeneration { photoOpening = nil } }
                try await activate(saved, token: token)
            }
        } catch { if token == importGeneration { self.error = error.localizedDescription } }
    }

    #if DEBUG
    private func configureAppStoreDemoIfNeeded() {
        guard let option = CommandLine.arguments.firstIndex(of: "--app-store-panel"),
              CommandLine.arguments.indices.contains(option + 1) else { return }
        let version13 = CommandLine.arguments.contains("--app-store-1.3")
        if version13 { setCropAspect(.fourFive) }
        switch CommandLine.arguments[option + 1] {
        case "Light" where version13:
            set(.exposure, to: 0.25)
        case "Color" where version13:
            set(.vibrance, to: 12)
        case "Curves" where version13:
            setCurve(.rgb, curve: ToneCurve(points: [.init(x: 0, y: 0), .init(x: 0.4, y: 0.5), .init(x: 1, y: 1)]))
        case "Effects" where version13:
            setEffect(.cinematicGlow, to: 12)
        case "Detail" where version13:
            setDetail(.sharpeningAmount, to: 35)
        case "Depth Lens":
            changeDepthLens {
                $0.enabled = true; $0.aperture = 1.4; $0.focal = 85
                $0.focusX = 0.46; $0.focusY = 0.38
            }
        case "Lighting":
            changeDepthLighting {
                $0.enabled = true; $0.intensity = 161; $0.distance = 0; $0.softness = 77
                $0.relief = 80; $0.azimuth = 68; $0.elevation = 20
                $0.red = version13 ? 1 : 0.03; $0.green = version13 ? 0.93 : 0.32; $0.blue = version13 ? 0.85 : 1
                $0.targetX = 0.48; $0.targetY = 0.40
            }
        case "Beauty":
            // The App Store simulator cannot always create Vision's inference context.
            // Populate the controls without requesting a render; device captures and the
            // production path continue to use the normal face-analysis pipeline.
            state.beauty = version13 ? BeautyState() : BeautyPreset.portrait.settings
        case "Masks":
            createMask(.radial)
        default:
            break
        }
    }
    #endif

    func loadLibrary() async {
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        do {
            let documents = try await store.list()
            libraryFolders = try await store.folders()
            libraryTags = try await store.tags()
            var entries: [LibraryDocument] = []
            for document in documents {
                entries.append(LibraryDocument(document: document,
                                               originalURL: await store.editingURL(for: document),
                                               isFavorite: await store.isFavorite(document.id),
                                               folderID: await store.folderID(for: document.id),
                                               tagIDs: await store.tagIDs(for: document.id)))
            }
            libraryDocuments = entries
        } catch { self.error = error.localizedDescription }
    }

    func openDocument(_ id: UUID) async {
        guard document?.id != id else { return }
        importGeneration += 1
        let token = importGeneration
        photoOpening = .original
        finishInteraction()
        defer { if token == importGeneration { photoOpening = nil } }
        do {
            let saved = try await store.load(id)
            try await activate(saved, token: token)
        } catch { if token == importGeneration { self.error = error.localizedDescription } }
    }

    func deleteDocument(_ id: UUID) async {
        do {
            if document?.id == id {
                finishInteraction()
                importGeneration += 1
                photoOpening = nil
                previewScheduler?.cancel(); generation += 1
                document = nil; originalSourceURL = nil; result = nil; state = EditState(); history = HistoryManager()
                beautyRequest &+= 1; beautyFaceCount = nil; isAnalyzingBeauty = false
                #if DEBUG
                beautyDebugMasks = nil
                #endif
                selectedMaskID = nil; selectedMaskComponentID = nil; showingOriginal = false
                isRendering = false
            }
            try await store.delete(id)
            libraryDocuments.removeAll { $0.id == id }
        } catch { self.error = error.localizedDescription }
    }

    func toggleFavorite(_ id: UUID) async {
        guard let index = libraryDocuments.firstIndex(where: { $0.id == id }) else { return }
        let favorite = !libraryDocuments[index].isFavorite
        do {
            try await store.setFavorite(favorite, for: id)
            guard let refreshedIndex = libraryDocuments.firstIndex(where: { $0.id == id }) else { return }
            libraryDocuments[refreshedIndex].isFavorite = favorite
        } catch { self.error = error.localizedDescription }
    }

    func setFavorites(_ favorite: Bool, for documentIDs: Set<UUID>) async {
        guard !documentIDs.isEmpty else { return }
        do {
            try await store.setFavorites(favorite, for: documentIDs)
            for index in libraryDocuments.indices where documentIDs.contains(libraryDocuments[index].id) {
                libraryDocuments[index].isFavorite = favorite
            }
        } catch { self.error = error.localizedDescription }
    }

    func createLibraryFolder(named name: String) async {
        do {
            let folder = try await store.createFolder(named: name)
            libraryFolders.append(folder)
            libraryFolders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch { self.error = error.localizedDescription }
    }

    func deleteLibraryFolder(_ id: UUID) async {
        do {
            try await store.deleteFolder(id)
            libraryFolders.removeAll { $0.id == id }
            for index in libraryDocuments.indices where libraryDocuments[index].folderID == id {
                libraryDocuments[index].folderID = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    func setLibraryFolder(_ folderID: UUID?, for documentID: UUID) async {
        do {
            try await store.setFolder(folderID, for: documentID)
            guard let index = libraryDocuments.firstIndex(where: { $0.id == documentID }) else { return }
            libraryDocuments[index].folderID = folderID
        } catch { self.error = error.localizedDescription }
    }

    func setLibraryFolder(_ folderID: UUID?, for documentIDs: Set<UUID>) async {
        guard !documentIDs.isEmpty else { return }
        do {
            try await store.setFolder(folderID, for: documentIDs)
            for index in libraryDocuments.indices where documentIDs.contains(libraryDocuments[index].id) {
                libraryDocuments[index].folderID = folderID
            }
        } catch { self.error = error.localizedDescription }
    }

    func createLibraryTag(named name: String) async {
        do {
            let tag = try await store.createTag(named: name)
            libraryTags.append(tag)
            libraryTags.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch { self.error = error.localizedDescription }
    }

    func deleteLibraryTag(_ id: UUID) async {
        do {
            try await store.deleteTag(id)
            libraryTags.removeAll { $0.id == id }
            for index in libraryDocuments.indices { libraryDocuments[index].tagIDs.remove(id) }
        } catch { self.error = error.localizedDescription }
    }

    func toggleLibraryTag(_ tagID: UUID, for documentID: UUID) async {
        guard let index = libraryDocuments.firstIndex(where: { $0.id == documentID }) else { return }
        let enabled = !libraryDocuments[index].tagIDs.contains(tagID)
        do {
            try await store.setTag(tagID, enabled: enabled, for: documentID)
            guard let refreshedIndex = libraryDocuments.firstIndex(where: { $0.id == documentID }) else { return }
            if enabled { libraryDocuments[refreshedIndex].tagIDs.insert(tagID) }
            else { libraryDocuments[refreshedIndex].tagIDs.remove(tagID) }
        } catch { self.error = error.localizedDescription }
    }

    func setLibraryTag(_ tagID: UUID, enabled: Bool, for documentIDs: Set<UUID>) async {
        guard !documentIDs.isEmpty else { return }
        do {
            try await store.setTag(tagID, enabled: enabled, for: documentIDs)
            for index in libraryDocuments.indices where documentIDs.contains(libraryDocuments[index].id) {
                if enabled { libraryDocuments[index].tagIDs.insert(tagID) }
                else { libraryDocuments[index].tagIDs.remove(tagID) }
            }
        } catch { self.error = error.localizedDescription }
    }

    func deleteDocuments(_ documentIDs: Set<UUID>) async {
        guard !documentIDs.isEmpty else { return }
        do {
            if let currentID = document?.id, documentIDs.contains(currentID) {
                finishInteraction()
                importGeneration += 1
                photoOpening = nil
                previewScheduler?.cancel(); generation += 1
                document = nil; originalSourceURL = nil; result = nil; state = EditState(); history = HistoryManager()
                beautyRequest &+= 1; beautyFaceCount = nil; isAnalyzingBeauty = false
                #if DEBUG
                beautyDebugMasks = nil
                #endif
                selectedMaskID = nil; selectedMaskComponentID = nil; showingOriginal = false
                isRendering = false
            }
            try await store.delete(documentIDs)
            libraryDocuments.removeAll { documentIDs.contains($0.id) }
        } catch {
            self.error = error.localizedDescription
            await loadLibrary()
        }
    }

    func importPhoto(at url: URL, temporary: Bool = false, originalAIParameters: AIImageParameters? = nil) async {
        importGeneration += 1
        let token = importGeneration
        photoOpening = .original
        finishInteraction()
        defer {
            if token == importGeneration { photoOpening = nil }
            if temporary { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        do {
            let imported = try await store.importPhoto(at: url, originalAIParameters: originalAIParameters)
            let original = await store.originalURL(for: imported)
            // Validate before replacing a working document.
            let preview = try await engine.render(url: original, state: imported.state, quality: .high)
            guard token == importGeneration else { return }
            previewScheduler?.cancel(); generation += 1
            document = imported; originalSourceURL = original; state = imported.state
            beautyRequest &+= 1; beautyFaceCount = nil; isAnalyzingBeauty = false
            #if DEBUG
            beautyDebugMasks = nil
            #endif
            originalPreview = preview.original
            history = HistoryManager(); result = preview
            selectedMaskID = nil; selectedMaskComponentID = nil; selectFirstMaskIfNeeded()
            brushMode = .paint
            showingOriginal = false; isRendering = false
            try await store.select(imported)
            await loadLibrary()
        } catch { if token == importGeneration { self.error = error.localizedDescription } }
    }

    /// Applying a complete AI render starts a new raster baseline, in the same
    /// document. The previous baseline and all its controls remain one Undo away.
    func applyAIImage(at url: URL, parameters: AIImageParameters, expectedSource: URL, expectedState: EditState) async -> Bool {
        finishInteraction()
        guard let document, let originalSourceURL, sourceURL == expectedSource, state == expectedState else {
            error = String(localized: "The photo has changed since this AI request. Generate again, or save the result as a new photo.")
            return false
        }
        var stored: AIImageReference?
        do {
            let reference = try await store.addAIImage(at: url, to: document, parameters: parameters)
            stored = reference
            var next = EditState()
            next.aiImage = reference
            let preview = try await engine.render(url: reference.url(relativeTo: originalSourceURL), state: next, quality: .high)
            try Task.checkCancellation()
            guard self.document?.id == document.id, sourceURL == expectedSource, state == expectedState else {
                throw AIApplyError.photoChanged
            }
            closeHealing()
            history.begin(String(localized: "AI edit"), state: state)
            previewScheduler?.cancel(); generation += 1
            state = next; result = preview; showingOriginal = false; isRendering = false
            selectedMaskID = nil; selectedMaskComponentID = nil; similaritySamplerID = nil
            beautyRequest &+= 1; beautyFaceCount = nil; isAnalyzingBeauty = false
            #if DEBUG
            beautyDebugMasks = nil
            #endif
            history.commit(state); persist()
            // Reflect the AI baseline in the existing library entry's thumbnail.
            if let index = libraryDocuments.firstIndex(where: { $0.id == document.id }) {
                libraryDocuments[index].document.state = state
                libraryDocuments[index].originalURL = reference.url(relativeTo: originalSourceURL)
            }
            return true
        } catch {
            if let stored { await store.removeUncommittedAIImage(stored, from: document) }
            self.error = error.localizedDescription
            return false
        }
    }

    private enum AIApplyError: LocalizedError {
        case photoChanged
        var errorDescription: String? {
            String(localized: "The photo has changed since this AI request. Generate again, or save the result as a new photo.")
        }
    }

    func beginInteraction(_ adjustment: Adjustment) {
        beginInteraction(adjustment.title)
    }
    func beginInteraction(_ name: String) {
        anchorLegacyMasks()
        // A new gesture may supersede an expensive final-quality preview.
        // Cancel once here, never on every movement within the gesture.
        if !interacting { previewScheduler?.cancel() }
        history.begin(name, state: state)
        interacting = true
    }
    func setCurve(_ channel: CurveChannel, curve: ToneCurve) {
        if !interacting { history.begin("\(channel.title) curve", state: state) }
        if let index = selectedMaskIndex { state.masks[index].adjustments.curves[channel] = curve }
        else { state.curves[channel] = curve }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setMixer(_ channel: MixerChannel, adjustment: MixerAdjustment) {
        if !interacting { history.begin("Color Mixer \(channel.title)", state: state) }
        if let index = selectedMaskIndex { state.masks[index].adjustments.colorMixer[channel] = adjustment }
        else { state.colorMixer[channel] = adjustment }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setGrading(_ grading: ColorGrading) {
        if !interacting { history.begin("Color grading", state: state) }
        if let index = selectedMaskIndex { state.masks[index].adjustments.colorGrading = grading.validated }
        else { state.colorGrading = grading.validated }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setEffect(_ adjustment: EffectAdjustment, to value: Double) {
        if !interacting { history.begin(adjustment.title, state: state) }
        if adjustment == .cinematicGlow { state.effects[adjustment] = value }
        else if let index = selectedMaskIndex { state.masks[index].adjustments.effects[adjustment] = value }
        else { state.effects[adjustment] = value }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func changeDepthLighting(_ change: (inout DepthLightingSettings) -> Void) {
        if !interacting { history.begin(String(localized: "Lighting"), state: state) }
        var settings = state.depthLighting ?? DepthLightingSettings()
        change(&settings)
        settings = settings.validated
        state.depthLighting = settings == DepthLightingSettings() ? nil : settings
        showingOriginal = false
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func changeDepthLens(_ change: (inout DepthLensSettings) -> Void) {
        if !interacting { history.begin(String(localized: "Depth Lens"), state: state) }
        var settings = state.depthLens ?? DepthLensSettings()
        change(&settings)
        state.depthLens = settings == DepthLensSettings() ? nil : settings.validated
        showingOriginal = false
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func focusDepthLens(_ point: MaskPoint) {
        guard state.depthLens?.enabled == true else { return }
        changeDepthLens { $0.focusX = point.x; $0.focusY = point.y }
    }
    func changeCreative(_ name: String, _ change: (inout CreativeEffectStack) -> Void) {
        if !interacting { history.begin(name, state: state) }
        change(&state.creative)
        state.creative = state.creative.validated
        showingOriginal = false
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setCreativeBypass(_ bypass: Bool) {
        finishInteraction(); bypassCreative = bypass; requestRender(.high)
    }
    @ObservationIgnored private var creativeTileEngine: RenderEngine?
    func creativeTile(region: CGRect, maximum: Int = 1024) async throws -> CGImage? {
        guard let sourceURL else { return nil }
        // Separate owner prevents tile decode from blocking interactive preview renders.
        if creativeTileEngine == nil { creativeTileEngine = RenderEngine() }
        return try await creativeTileEngine!.renderFullResolutionTile(url: sourceURL, state: state,
            region: region, maximum: maximum, bypassCreative: bypassCreative)
    }
    func setDetail(_ adjustment: DetailAdjustment, to value: Double) {
        if !interacting { history.begin(adjustment.title, state: state) }
        if let index = selectedMaskIndex { state.masks[index].adjustments.detail[adjustment] = value }
        else { state.detail[adjustment] = value }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func analyzeBeautyFaces() async {
        #if DEBUG
        if let option = CommandLine.arguments.firstIndex(of: "--app-store-panel"),
           CommandLine.arguments.indices.contains(option + 1),
           CommandLine.arguments[option + 1] == "Beauty" {
            beautyFaceCount = 1
            beautyAnalysisError = nil
            isAnalyzingBeauty = false
            return
        }
        #endif
        guard let sourceURL, let documentID = document?.id else { return }
        beautyRequest &+= 1
        let token = beautyRequest, importToken = importGeneration
        let snapshot = state
        beautyFaceCount = nil
        beautyAnalysisError = nil
        #if DEBUG
        beautyDebugMasks = nil
        #endif
        isAnalyzingBeauty = true
        defer { if token == beautyRequest { isAnalyzingBeauty = false } }
        do {
            let masks = try await engine.beautyAnalysis(url: sourceURL, state: snapshot)
            guard token == beautyRequest, importToken == importGeneration,
                  document?.id == documentID, state.effectiveGeometry == snapshot.effectiveGeometry,
                  state.optics == snapshot.optics,
                  state.suspendedSections.contains(.optics) == snapshot.suspendedSections.contains(.optics),
                  !Task.isCancelled else { return }
            beautyFaceCount = masks.faceCount
            #if DEBUG
            beautyDebugMasks = masks
            #endif
        } catch is CancellationError { }
        catch { if token == beautyRequest, document?.id == documentID { beautyAnalysisError = error.localizedDescription } }
    }
    func setBeauty(_ control: BeautyControl, to value: Double) {
        if !interacting { history.begin(control.title, state: state) }
        state.beauty[control] = value
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setBeautyV2(_ control: BeautyV2Control, to value: Double) {
        if !interacting { history.begin(control.title, state: state) }
        var finishing = state.beauty.finishing ?? BeautyV2Settings()
        finishing[control] = value
        state.beauty.finishing = finishing.hasStoredValues ? finishing : nil
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func applyBeautyPreset(_ preset: BeautyPreset) {
        finishInteraction()
        history.begin(preset.title, state: state)
        let corrections = state.beauty.corrections
        state.beauty = preset.settings
        state.beauty.corrections = corrections
        history.commit(state); persist(); requestRender(.high)
    }
    func resetBeauty() {
        closeHealing()
        guard state.beauty != BeautyState() else { return }
        history.begin("Reset Beauty", state: state)
        state.beauty = BeautyState()
        history.commit(state); persist(); requestRender(.high)
    }
    func setOptics(_ adjustment: OpticsAdjustment, to value: Double) {
        if !interacting { history.begin(adjustment.title, state: state) }
        state.optics[adjustment] = value
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func setProfileCorrection(_ enabled: Bool) {
        finishInteraction()
        history.begin("Lens profile", state: state)
        state.optics.profileCorrection = enabled
        history.commit(state); persist(); requestRender(.high)
    }
    private func anchorLegacyMasks() {
        let geometry = state.effectiveGeometry
        for layer in state.masks.indices {
            for component in state.masks[layer].components.indices
                where state.masks[layer].components[component].geometry == nil {
                state.masks[layer].components[component].geometry = geometry
            }
        }
    }
    func setGeometry(_ adjustment: GeometryAdjustment, to value: Double) {
        anchorLegacyMasks()
        if !interacting { history.begin(adjustment.title, state: state) }
        state.geometry[adjustment] = value
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    /// A UI-only context image reveals what lies outside the crop. The saved
    /// state, ordinary preview and export continue to use the actual crop.
    func cropContextPreview(url: URL, state: EditState, bypassCreative: Bool) async throws -> CGImage {
        try await engine.render(url: url, state: state, quality: .high, bypassCreative: bypassCreative).image
    }

    func setCropAspect(_ aspect: CropAspect) {
        finishInteraction()
        anchorLegacyMasks()
        history.begin("Format \(aspect.title)", state: state)
        state.geometry.aspect = aspect
        history.commit(state); persist(); requestRender(.high)
    }
    func rotateGeometry(clockwise: Bool) {
        finishInteraction()
        anchorLegacyMasks()
        history.begin(clockwise ? "Rotate right" : "Rotate left", state: state)
        state.geometry.quarterTurns += clockwise ? 1 : -1
        state.geometry = state.geometry.validated
        history.commit(state); persist(); requestRender(.high)
    }
    func toggleGeometryFlip(horizontal: Bool) {
        finishInteraction()
        anchorLegacyMasks()
        history.begin(horizontal ? "Flip horizontally" : "Flip vertically", state: state)
        if horizontal { state.geometry.flipHorizontal.toggle() }
        else { state.geometry.flipVertical.toggle() }
        history.commit(state); persist(); requestRender(.high)
    }
    func autoStraighten() async {
        finishInteraction()
        guard !isAnalyzingGeometry, let image = result?.image, let documentID = document?.id else { return }
        isAnalyzingGeometry = true
        defer { isAnalyzingGeometry = false }
        do {
            let correction = try await geometryAnalyzer.straightenAngle(from: image)
            try Task.checkCancellation()
            guard document?.id == documentID else { return }
            let current = state.geometry.straighten
            let updated = min(GeometryAdjustment.straighten.range.upperBound,
                              max(GeometryAdjustment.straighten.range.lowerBound, current + correction))
            guard abs(updated - current) >= 0.01 else { return }
            anchorLegacyMasks()
            history.begin("Redressement automatique", state: state)
            state.geometry.straighten = updated
            history.commit(state); persist(); requestRender(.high)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
    func autoPerspective() async {
        finishInteraction()
        guard !isAnalyzingGeometry, let image = result?.image, let documentID = document?.id else { return }
        isAnalyzingGeometry = true
        defer { isAnalyzingGeometry = false }
        do {
            let correction = try await geometryAnalyzer.perspectiveCorrection(from: image)
            try Task.checkCancellation()
            guard document?.id == documentID else { return }
            let currentVertical = state.geometry.perspectiveVertical
            let currentHorizontal = state.geometry.perspectiveHorizontal
            let vertical = min(GeometryAdjustment.perspectiveVertical.range.upperBound,
                               max(GeometryAdjustment.perspectiveVertical.range.lowerBound,
                                   currentVertical + correction.vertical))
            let horizontal = min(GeometryAdjustment.perspectiveHorizontal.range.upperBound,
                                 max(GeometryAdjustment.perspectiveHorizontal.range.lowerBound,
                                     currentHorizontal + correction.horizontal))
            guard abs(vertical - currentVertical) >= 0.01 || abs(horizontal - currentHorizontal) >= 0.01 else { return }
            anchorLegacyMasks()
            history.begin("Perspective automatique", state: state)
            state.geometry.perspectiveVertical = vertical
            state.geometry.perspectiveHorizontal = horizontal
            history.commit(state); persist(); requestRender(.high)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
    func set(_ adjustment: Adjustment, to value: Double) {
        if !interacting { history.begin(adjustment.title, state: state) }
        if let index = selectedMaskIndex { state.masks[index].adjustments.set(adjustment, to: value) }
        else { state[adjustment] = value }
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    var adjustablePresetID: UUID? {
        guard let blend = state.presetBlend, blend.maskID == selectedMaskID, blend.matches(state) else { return nil }
        return blend.presetID
    }
    var presetPercent: Double { state.presetBlend?.percent ?? 100 }

    func preparePresetAmount(_ preset: Preset) {
        // A short Apply already captured the baseline. Opening its amount must
        // never apply it again or replace that baseline with the 100% image.
        guard adjustablePresetID != preset.id else { return }
        guard PresetIntensity.canBlend(state, preset.applying(to: state)) else {
            error = String(localized: "Too many successive preset blends. Undo an earlier preset before adjusting another.")
            return
        }
        applyPreset(preset)
    }
    func setPresetPercent(_ percent: Double) {
        guard adjustablePresetID != nil, let blend = state.presetBlend else { return }
        if !interacting { history.begin(String(localized: "Preset amount"), state: state) }
        state = PresetIntensity.state(from: blend.before, to: blend.after, percent: percent,
                                      presetID: blend.presetID, maskID: blend.maskID)
        selectFirstMaskIfNeeded()
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func applyPreset(_ preset: Preset) {
        if adjustablePresetID == preset.id { setPresetPercent(100); return }
        finishInteraction()
        anchorLegacyMasks()
        let before = state
        var after = state
        if let index = selectedMaskIndex, !preset.sections.contains(.masks) {
            let applied = preset.applying(to: state.masks[index].adjustments.editState)
            if preset.sections.contains(.creative) {
                after.creative = applied.creative
                for i in after.creative.effects.indices { after.creative.effects[i].maskID = selectedMaskID }
            }
            after.masks[index].adjustments = LocalAdjustmentState(editState: applied).validated
        } else {
            after = preset.applying(to: state)
        }
        history.begin("Preset · \(preset.name)", state: state)
        state = after
        selectFirstMaskIfNeeded()
        if PresetIntensity.canBlend(before, after) {
            state = PresetIntensity.state(from: before, to: after, percent: 100,
                                          presetID: preset.id, maskID: selectedMaskID)
        }
        history.commit(state); persist(); requestRender(.high)
    }
    var selectedMask: LocalMask? { state.masks.first { $0.id == selectedMaskID } }
    var activeLayerName: String { selectedMask?.name ?? String(localized: "Whole photo") }
    var activeState: EditState {
        guard let index = selectedMaskIndex else { return state }
        var projected = state.masks[index].adjustments.editState
        projected.optics = state.optics
        projected.geometry = state.geometry
        return projected
    }
    var maskRenderGeometry: MaskRenderGeometry? {
        guard let result else { return nil }
        return MaskRenderGeometry(sourceSize: CGSize(width: result.original.width, height: result.original.height),
                                  current: state.effectiveGeometry)
    }
    var selectedMaskGeometry: MaskGeometry? {
        guard let component = selectedMaskComponent else { return nil }
        return maskRenderGeometry?.mapping(component)
    }
    var selectedMaskComponent: MaskComponent? {
        selectedMask?.components.first { $0.id == selectedMaskComponentID }
    }
    func selectMask(_ id: UUID) {
        guard let mask = state.masks.first(where: { $0.id == id }) else { selectBaseLayer(); return }
        finishInteraction(); selectedMaskID = id
        selectedMaskComponentID = mask.components.last?.id
        similaritySamplerID = nil
        showingOriginal = false
    }
    func selectBaseLayer() {
        finishInteraction()
        selectedMaskID = nil
        selectedMaskComponentID = nil
        similaritySamplerID = nil
        showingOriginal = false
    }
    func selectMaskComponent(_ id: UUID) {
        guard selectedMask?.components.contains(where: { $0.id == id }) == true else { return }
        similaritySamplerID = nil
        finishInteraction(); selectedMaskComponentID = id; showingOriginal = false
    }
    func setSelectedMaskComponentOperation(_ operation: MaskOperation) {
        finishInteraction(); guard let (maskIndex, componentIndex) = selectedComponentIndex,
                                   state.masks[maskIndex].components[componentIndex].operation != operation else { return }
        history.begin(operation == .add ? "Additive component" : "Subtractive component", state: state)
        state.masks[maskIndex].components[componentIndex].operation = operation
        history.commit(state); persist(); requestRender(.high)
    }
    func moveSelectedMaskComponent(by offset: Int) {
        finishInteraction(); guard let (maskIndex, componentIndex) = selectedComponentIndex else { return }
        let destination = min(state.masks[maskIndex].components.count - 1, max(0, componentIndex + offset))
        guard destination != componentIndex else { return }
        history.begin(destination > componentIndex ? "Move component later" : "Move component earlier", state: state)
        let component = state.masks[maskIndex].components.remove(at: componentIndex)
        state.masks[maskIndex].components.insert(component, at: destination)
        history.commit(state); persist(); requestRender(.high)
    }
    func deleteSelectedMaskComponent() {
        finishInteraction(); guard let (maskIndex, componentIndex) = selectedComponentIndex,
                                   state.masks[maskIndex].components.count > 1 else { return }
        history.begin("Delete component", state: state)
        cancelMaskRequest()
        similaritySamplerID = nil
        state.masks[maskIndex].components.remove(at: componentIndex)
        let replacement = min(componentIndex, state.masks[maskIndex].components.count - 1)
        selectedMaskComponentID = state.masks[maskIndex].components[replacement].id
        history.commit(state); persist(); requestRender(.high)
    }
    func setSelectedMaskShape(_ shape: MaskShape) {
        guard let (maskIndex, componentIndex) = selectedComponentIndex else { return }
        if !interacting { history.begin("Transform component", state: state) }
        var component = state.masks[maskIndex].components[componentIndex]
        component.shape = shape
        var mask = state.masks[maskIndex]
        mask.components[componentIndex] = component.validated
        state.masks[maskIndex] = mask
        showingOriginal = false
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func createMask(_ kind: MaskKind) {
        finishInteraction(); history.begin("Create mask", state: state)
        let component = MaskComponent(shape: kind.shape(), geometry: state.effectiveGeometry)
        let mask = LocalMask(name: "\(kind.title) \(state.masks.count + 1)", components: [component])
        state.masks.append(mask); selectedMaskID = mask.id; selectedMaskComponentID = component.id
        if kind == .brush { brushMode = .paint }
        history.commit(state); persist(); requestRender(.high); showingOriginal = false
    }
    func addMaskComponent(_ kind: MaskKind, operation: MaskOperation) {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        history.begin(operation == .add ? "Add to mask" : "Subtract from mask", state: state)
        let component = MaskComponent(operation: operation, shape: kind.shape(), geometry: state.effectiveGeometry)
        state.masks[index].components.append(component); selectedMaskComponentID = component.id
        if kind == .brush { brushMode = .paint }
        history.commit(state); persist(); requestRender(.high)
    }
    func generateSmartMask(_ kind: SmartMaskKind, operation: MaskOperation? = nil) async {
        finishInteraction()
        guard !isGeneratingMask, let image = result?.image, let documentID = document?.id else { return }
        let targetMaskID = operation == nil ? nil : selectedMaskID
        guard operation == nil || selectedMask != nil else { return }
        maskRequest &+= 1
        let token = maskRequest
        isGeneratingMask = true
        let sampledGeometry = state.effectiveGeometry
        defer { if token == maskRequest { isGeneratingMask = false } }
        do {
            let generated = try await maskGenerator.generate(kind, from: image)
            try Task.checkCancellation()
            guard token == maskRequest, document?.id == documentID, state.effectiveGeometry == sampledGeometry else { return }
            if let targetMaskID {
                guard selectedMaskID == targetMaskID, state.masks.contains(where: { $0.id == targetMaskID }) else { return }
            }
            history.begin(operation == nil ? "Detect \(kind.title)" : "Edit with \(kind.title)", state: state)
            let component = MaskComponent(operation: operation ?? .add, shape: .generated(generated), geometry: sampledGeometry)
            if operation != nil, let index = selectedMaskIndex {
                state.masks[index].components.append(component)
                selectedMaskComponentID = component.id
            } else {
                let mask = LocalMask(name: kind.title, components: [component])
                state.masks.append(mask)
                selectedMaskID = mask.id
                selectedMaskComponentID = component.id
            }
            history.commit(state); persist(); requestRender(.high); showingOriginal = false
        } catch is CancellationError {
        } catch {
            if token == maskRequest { self.error = error.localizedDescription }
        }
    }
    func commitMagicMask(_ generated: GeneratedMask, operation: MaskOperation? = nil) {
        finishInteraction()
        history.begin(operation == nil ? "Magic Selection" : "Edit with Magic Selection", state: state)
        let component = MaskComponent(operation: operation ?? .add, shape: .generated(generated), geometry: state.effectiveGeometry)
        if operation != nil, let index = selectedMaskIndex {
            state.masks[index].components.append(component)
            selectedMaskComponentID = component.id
        } else {
            let mask = LocalMask(name: String(localized: "Magic Selection"), components: [component])
            state.masks.append(mask)
            selectedMaskID = mask.id
            selectedMaskComponentID = component.id
        }
        history.commit(state)
        persist()
        requestRender(.high)
        showingOriginal = false
    }
    func deleteSelectedMask() {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        history.begin("Delete layer", state: state)
        state.removeMask(id: state.masks[index].id)
        cancelMaskRequest()
        similaritySamplerID = nil
        selectedMaskID = nil; selectedMaskComponentID = nil
        brushMode = .paint
        showingOriginal = false
        history.commit(state)
        persist(); requestRender(.high, force: true)
    }
    private func cancelMaskRequest() {
        maskRequest &+= 1
        isGeneratingMask = false
    }
    func renameSelectedLayer(to name: String) {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !cleanName.isEmpty, cleanName != state.masks[index].name else { return }
        history.begin("Rename layer", state: state)
        state.masks[index].name = cleanName
        history.commit(state); persist()
    }
    func toggleSelectedLayerVisibility() {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        history.begin(state.masks[index].isVisible ? "Hide layer" : "Show layer", state: state)
        state.masks[index].isVisible.toggle()
        history.commit(state); persist(); requestRender(.high)
    }
    func setSelectedLayerOpacity(_ opacity: Double) {
        guard let index = selectedMaskIndex else { return }
        if !interacting { history.begin("Layer opacity", state: state) }
        state.masks[index].opacity = opacity.isFinite ? min(100, max(0, opacity)) : 100
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func moveSelectedLayer(by offset: Int) {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        let destination = min(state.masks.count - 1, max(0, index + offset))
        guard destination != index else { return }
        history.begin(destination > index ? "Apply layer later" : "Apply layer earlier", state: state)
        let layer = state.masks.remove(at: index)
        state.masks.insert(layer, at: destination)
        history.commit(state); persist(); requestRender(.high)
    }
    func toggleMaskInversion() {
        finishInteraction(); guard let index = selectedMaskIndex else { return }
        history.begin("Invert mask", state: state)
        state.masks[index].inverted.toggle(); history.commit(state); persist(); requestRender(.high)
    }
    func setLocalAdjustment(_ adjustment: LocalAdjustment, to value: Double) {
        guard let index = selectedMaskIndex else { return }
        if !interacting { history.begin("Mask · \(adjustment.title)", state: state) }
        state.masks[index].adjustments[adjustment] = value
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func resetLocalAdjustment(_ adjustment: LocalAdjustment) {
        finishInteraction(); setLocalAdjustment(adjustment, to: 0)
    }
    func setMaskParameter(_ parameter: MaskParameter, to value: Double) {
        guard let (maskIndex, componentIndex) = selectedComponentIndex else { return }
        if !interacting { history.begin("Mask · \(parameter.title)", state: state) }
        var shape = state.masks[maskIndex].components[componentIndex].shape
        switch shape {
        case .brush(var brush):
            switch parameter {
            case .size: brush.size = value; case .feather: brush.feather = value
            case .flow: brush.flow = value; case .opacity: brush.opacity = value
            default: break
            }
            shape = .brush(brush.validated)
        case .linear(var linear):
            switch parameter {
            case .angle: linear.angle = value
            case .centerX: linear.center.x = value / 100
            case .centerY: linear.center.y = value / 100
            case .feather: linear.feather = value
            default: break
            }
            shape = .linear(linear.validated)
        case .radial(var radial):
            switch parameter {
            case .centerX: radial.center.x = value / 100
            case .centerY: radial.center.y = value / 100
            case .radiusX: radial.radiusX = value / 100
            case .radiusY: radial.radiusY = value / 100
            case .feather: radial.feather = value
            default: break
            }
            shape = .radial(radial.validated)
        case .similarity(var similarity):
            switch parameter {
            case .tolerance: similarity.tolerance = value
            case .centerX: similarity.influence.center.x = value / 100
            case .centerY: similarity.influence.center.y = value / 100
            case .radiusX: similarity.influence.radiusX = value / 100
            case .radiusY: similarity.influence.radiusY = value / 100
            case .feather: similarity.influence.feather = value
            default: break
            }
            shape = .similarity(similarity.validated)
        case .generated:
            return
        }
        var mask = state.masks[maskIndex]
        mask.components[componentIndex].shape = shape
        state.masks[maskIndex] = mask
        requestRender(interacting ? .interactive : .high)
        if !interacting { history.commit(state); persist() }
    }
    func beginBrushStroke(displayScale: CGFloat) {
        guard brushMode != .pan else { return }
        guard let (maskIndex, componentIndex) = selectedComponentIndex,
              case .brush(var brush) = state.masks[maskIndex].components[componentIndex].shape else { return }
        history.begin(brushMode == .paint ? "Paint mask" : "Erase mask", state: state)
        interacting = true
        let effectiveSize = brush.size / Double(max(1, displayScale))
        if brushMode == .paint {
            while brush.strokeFeathers.count < brush.strokes.count {
                brush.strokeFeathers.append(brush.feather)
            }
            brush.strokes.append([])
            brush.strokeSizes.append(effectiveSize)
            brush.strokeFeathers.append(brush.feather)
            while brush.strokeStrengths.count < brush.strokes.count - 1 {
                brush.strokeStrengths.append(brush.flow / 100 * brush.opacity / 100)
            }
            brush.strokeStrengths.append(brush.flow / 100 * brush.opacity / 100)
        } else {
            while brush.eraseStrokeFeathers.count < brush.eraseStrokes.count {
                brush.eraseStrokeFeathers.append(brush.feather)
            }
            brush.eraseStrokes.append([])
            brush.eraseStrokeSizes.append(effectiveSize)
            brush.eraseStrokeFeathers.append(brush.feather)
            while brush.eraseStrokeStrengths.count < brush.eraseStrokes.count - 1 {
                brush.eraseStrokeStrengths.append(brush.flow / 100 * brush.opacity / 100)
            }
            brush.eraseStrokeStrengths.append(brush.flow / 100 * brush.opacity / 100)
        }
        state.masks[maskIndex].components[componentIndex].shape = .brush(brush)
        showingOriginal = false
    }
    func appendBrushPoint(_ point: MaskPoint) {
        guard interacting, let (maskIndex, componentIndex) = selectedComponentIndex,
              case .brush(var brush) = state.masks[maskIndex].components[componentIndex].shape,
              brushMode == .paint ? !brush.strokes.isEmpty : !brush.eraseStrokes.isEmpty else { return }
        let map = selectedMaskGeometry
        let stored = map?.stored(point) ?? point
        let scale = map?.brushSizeScale(at: point) ?? 1
        if brushMode == .paint, brush.strokes.last?.isEmpty == true, !brush.strokeSizes.isEmpty {
            brush.strokeSizes[brush.strokeSizes.count - 1] /= scale
        } else if brushMode == .erase, brush.eraseStrokes.last?.isEmpty == true, !brush.eraseStrokeSizes.isEmpty {
            brush.eraseStrokeSizes[brush.eraseStrokeSizes.count - 1] /= scale
        }
        if brushMode == .paint { brush.strokes[brush.strokes.count - 1].append(stored.validated) }
        else { brush.eraseStrokes[brush.eraseStrokes.count - 1].append(stored.validated) }
        state.masks[maskIndex].components[componentIndex].shape = .brush(brush)
        requestRender(.interactive)
    }
    func finishBrushStroke() {
        guard interacting, let (maskIndex, componentIndex) = selectedComponentIndex,
              case .brush(var brush) = state.masks[maskIndex].components[componentIndex].shape else {
            finishInteraction()
            return
        }
        if brushMode == .paint, brush.strokes.last?.isEmpty == true {
            brush.strokes.removeLast()
            if !brush.strokeSizes.isEmpty { brush.strokeSizes.removeLast() }
            if !brush.strokeFeathers.isEmpty { brush.strokeFeathers.removeLast() }
            if !brush.strokeStrengths.isEmpty { brush.strokeStrengths.removeLast() }
        } else if brushMode == .erase, brush.eraseStrokes.last?.isEmpty == true {
            brush.eraseStrokes.removeLast()
            if !brush.eraseStrokeSizes.isEmpty { brush.eraseStrokeSizes.removeLast() }
            if !brush.eraseStrokeFeathers.isEmpty { brush.eraseStrokeFeathers.removeLast() }
            if !brush.eraseStrokeStrengths.isEmpty { brush.eraseStrokeStrengths.removeLast() }
        }
        // Assign the completed value as a whole so Observation publishes the final
        // stroke independently from the transient overlay used while the finger moves.
        var mask = state.masks[maskIndex]
        mask.components[componentIndex].shape = .brush(brush.validated)
        state.masks[maskIndex] = mask
        finishInteraction()
    }
    func finishInteraction() {
        guard interacting else { return }
        interacting = false
        history.commit(state)
        persist()
        requestRender(.high)
    }
    func reset(_ adjustment: Adjustment) {
        finishInteraction()
        set(adjustment, to: 0)
    }
    func resetEffect(_ adjustment: EffectAdjustment) {
        finishInteraction()
        setEffect(adjustment, to: 0)
    }
    func resetDetail(_ adjustment: DetailAdjustment) {
        finishInteraction()
        setDetail(adjustment, to: adjustment.defaultValue)
    }
    func resetOptics(_ adjustment: OpticsAdjustment) {
        finishInteraction()
        setOptics(adjustment, to: 0)
    }
    func resetGeometry(_ adjustment: GeometryAdjustment) {
        finishInteraction()
        setGeometry(adjustment, to: adjustment.defaultValue)
    }
    func resetGeometry() {
        finishInteraction()
        anchorLegacyMasks()
        history.begin("Reset geometry", state: state)
        state.geometry = GeometrySettings()
        history.commit(state); persist(); requestRender(.high)
    }
    func resetAll() {
        finishInteraction()
        let changedSource = state.aiImage != nil
        history.begin("Reset", state: state)
        state = EditState()
        selectedMaskID = nil; selectedMaskComponentID = nil
        brushMode = .paint
        history.commit(state)
        persist(); requestRender(.high, force: changedSource)
    }
    func toggleSection(_ section: AdjustmentSection) {
        guard section.supportsEyeToggle else { return }
        finishInteraction()
        history.begin(String(localized: "Toggle tab effect"), state: state)
        if section == .geometry { anchorLegacyMasks() }
        if state.suspendedSections.remove(section) == nil { state.suspendedSections.insert(section) }
        showingOriginal = false
        history.commit(state); persist(); requestRender(.high, force: true)
    }
    func undo() {
        finishInteraction()
        guard let previous = history.undo() else { return }
        let force = state.masks != previous.masks || state.suspendedSections != previous.suspendedSections || state.aiImage != previous.aiImage
        state = previous; selectFirstMaskIfNeeded(); persist(); requestRender(.high, force: force)
    }
    func redo() {
        finishInteraction()
        guard let next = history.redo() else { return }
        let force = state.masks != next.masks || state.suspendedSections != next.suspendedSections || state.aiImage != next.aiImage
        state = next; selectFirstMaskIfNeeded(); persist(); requestRender(.high, force: force)
    }
    func exportRequest() -> ExportRequest? {
        finishInteraction()
        guard let sourceURL, let document else { return nil }
        return ExportRequest(sourceURL: sourceURL, state: state, name: document.originalName)
    }
    var exportEngine: RenderEngine { engine }
    func mixerCoverage(_ request: MixerCoverageRequest) async throws -> CGImage {
        try await engine.mixerCoverage(request)
    }

    func memoryWarning() {
        Task { await engine.clearCaches() }
    }
    func flush() { finishInteraction(); persist() }

    private func persist() {
        guard var document else { return }
        document.state = state
        self.document = document
        revision += 1
        let revision = revision
        Task {
            do { try await store.save(document, revision: revision) }
            catch { self.error = error.localizedDescription }
        }
    }
    private func activate(_ saved: PhotoDocument, token: Int) async throws {
        let url = await store.originalURL(for: saved)
        guard token == importGeneration else { return }
        if isImporting && (saved.state.depthLens?.enabled == true || saved.state.depthLighting?.isActive == true) {
            photoOpening = .withDepth
        }
        let editingURL = saved.state.aiImage?.url(relativeTo: url) ?? url
        let importedPreview: CGImage?
        if saved.state.aiImage != nil {
            importedPreview = try await engine.render(url: url, state: EditState(), quality: .high).original
        } else { importedPreview = nil }
        let preview = try await engine.render(url: editingURL, state: saved.state, quality: .high)
        guard token == importGeneration else { return }
        previewScheduler?.cancel(); generation += 1
        originalPreview = importedPreview ?? preview.original
        document = saved; state = saved.state; originalSourceURL = url; result = preview
        beautyRequest &+= 1; beautyFaceCount = nil; isAnalyzingBeauty = false
        #if DEBUG
        beautyDebugMasks = nil
        #endif
        history = HistoryManager(); selectedMaskID = nil; selectedMaskComponentID = nil
        selectFirstMaskIfNeeded(); brushMode = .paint; showingOriginal = false; isRendering = false
        try await store.select(saved)
    }
    /// Matte editing updates only the overlay. Develop once with the latest state
    /// when returning to a photographic adjustment panel.
    func setMaskEditingPreview(_ active: Bool) {
        guard maskEditingPreview != active else { return }
        finishInteraction()
        maskEditingPreview = active
        if active {
            deferredMaskRender = deferredMaskRender || isRendering
            previewScheduler?.cancel(); generation += 1; isRendering = false
        } else if deferredMaskRender {
            deferredMaskRender = false
            requestRender(.high)
        }
    }
    private func requestRender(_ quality: PreviewQuality, force: Bool = false) {
        if maskEditingPreview && !force { deferredMaskRender = true; return }
        if force { deferredMaskRender = false }
        guard let sourceURL else { return }
        generation += 1
        isRendering = true
        if previewScheduler == nil {
            let renderer = engine
            previewScheduler = LatestRenderScheduler(minimumInterval: .milliseconds(16),
                render: { request in
                    try await renderer.render(url: request.url, state: request.state, quality: request.quality,
                                              bypassCreative: request.bypassCreative)
                },
                completed: { [weak self] request, outcome in self?.acceptPreview(request, outcome: outcome) })
        }
        previewScheduler?.submit(PreviewRenderRequest(generation: generation, url: sourceURL, state: state,
                                                     quality: quality, bypassCreative: bypassCreative))
    }

    private func acceptPreview(_ request: PreviewRenderRequest, outcome: Result<RenderResult, Error>) {
        guard sourceURL == request.url, bypassCreative == request.bypassCreative else { return }
        let current = request.generation == generation
        switch outcome {
        case .success(let rendered):
            // During a gesture, show completed frames while newer input waits.
            // After release/Undo/Auto, only the exact final state may replace the photo.
            guard current || (interacting && request.quality == .interactive) else { return }
            result = rendered
            isRendering = !current
        case .failure(let error):
            guard current else { return }
            isRendering = false
            self.error = error.localizedDescription
        }
    }

    private var selectedMaskIndex: Int? { state.masks.firstIndex { $0.id == selectedMaskID } }
    private var selectedComponentIndex: (Int, Int)? {
        guard let mask = selectedMaskIndex,
              let component = state.masks[mask].components.firstIndex(where: { $0.id == selectedMaskComponentID })
        else { return nil }
        return (mask, component)
    }
    private func selectFirstMaskIfNeeded() {
        similaritySamplerID = nil
        if let selectedMaskID, let mask = state.masks.first(where: { $0.id == selectedMaskID }) {
            if let selectedMaskComponentID,
               mask.components.contains(where: { $0.id == selectedMaskComponentID }) { return }
            selectedMaskComponentID = mask.components.last?.id
            return
        }
        selectedMaskID = nil
        selectedMaskComponentID = nil
    }
}
