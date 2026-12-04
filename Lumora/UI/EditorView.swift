import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct EditorView: View {
    @State private var session = EditorSession()
    @State private var selection: PhotosPickerItem?
    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var showLibrary = false
    @State private var showFullscreenPhoto = false
    @State private var photoLoading = false
    @State private var placingLightingSubject = true
    @State private var panel: Panel = .light
    @State private var controlsVisible = false
    @State private var windowLandscape: Bool?
    @State private var tabScrollEdges = TabScrollEdges()
    @State private var geometryMode = GeometryEditorMode.crop
    @State private var cropContextImage: CGImage?
    @State private var cropContextError: String?
    @State private var maskOverlayVisible = true
    @State private var clippingPressed = false
    @State private var clippingOverlay: CGImage?
    @State private var clippingSource: CGImage?
    @State private var clippingRequest = 0
    @State private var clippingActivationCount = 0
    @State private var exportPresentation: ExportPresentation?
    @State private var showHeaderOptions = false
    @State private var exporter = ExportController()
    @State private var presetController = PresetController()
    @State private var aiController = AIImageController()
    @State private var focusedAdjustmentID: String?
    @State private var selectedCreativeEffectID: UUID?
    @State private var selectedEffectParameter = EffectAdjustment.cinematicGlow.rawValue
    @State private var curveCollapsed = false
    @State private var curveChannel: CurveChannel = .rgb
    @State private var curveEditMode = false
    @State private var curveEyedropper = false
    @State private var curveSelectedPoint: Int?
    @State private var curveSample: CurveSample?
    @State private var curveSamplingBuffer: CurveSamplingBuffer?
    @State private var selectedLightParameter = Adjustment.exposure.rawValue
    @State private var selectedColorParameter = Adjustment.temperature.rawValue
    @State private var colorToolsMode = ColorToolsView.Mode.mixer
    @State private var gradingWheelRange: GradingRange?
    @State private var mixerChannel = MixerChannel.red
    @State private var mixerZonesVisible = false
    @State private var mixerCoverageImage: CGImage?
    private var mixerCoverageRequest: MixerCoverageRequest? {
        guard activeToolPanel == .colorTools, colorToolsMode == .mixer, mixerZonesVisible,
              !session.state.suspendedSections.contains(.colorTools), let url = session.editingURL else { return nil }
        if session.selectedMaskID != nil && session.state.suspendedSections.contains(.masks) { return nil }
        return MixerCoverageRequest(source: MixerCoverageSource(url: url, state: session.state, maskID: session.selectedMaskID),
                                    channel: mixerChannel)
    }
    @AppStorage("editor.controlsSide") private var controlsSideRaw = ControlsSide.leading.rawValue
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    private enum ControlsSide: String { case leading, trailing }
    private var controlsSide: ControlsSide { ControlsSide(rawValue: controlsSideRaw) ?? .leading }
    private typealias Panel = EditorPanel
    @AppStorage("editor.showHistogram") private var showHistogram = true
    @AppStorage("export.includeMetadata") private var includeMetadataInExport = true
    @AppStorage("editor.tabOrder") private var tabOrder = ""
    @AppStorage("editor.hiddenTabs") private var hiddenTabs = ""
    @AppStorage("editor.sortTabsByRecentUse") private var sortTabsByRecentUse = false
    @AppStorage("editor.recentTabs") private var recentTabs = ""
    @AppStorage("editor.helpFirstApplied") private var helpFirstApplied = false
    @State private var showSettingsSheet = false
    private var visiblePanels: [Panel] {
        EditorTabPreferences.visible(order: tabOrder, hidden: hiddenTabs,
                                     recent: sortTabsByRecentUse ? recentTabs : nil)
    }

    private struct TabScrollEdges: Equatable {
        var hasPrevious = false
        var hasNext = false
    }

    private struct ExportPresentation: Identifiable {
        let request: ExportRequest
        let directlyToPhotos: Bool
        var id: UUID { request.id }
    }

    private struct CropPreviewRequest: Equatable {
        let url: URL
        let state: EditState
        let bypassCreative: Bool
    }
    private var cropPreviewRequest: CropPreviewRequest? {
        guard geometryToolsActive, geometryMode == .crop, let url = session.editingURL else { return nil }
        var state = session.state
        state.geometry = state.geometry.withoutCrop
        return CropPreviewRequest(url: url, state: state, bypassCreative: session.bypassCreative)
    }

    private var activeToolPanel: Panel? { controlsVisible ? panel : nil }
    private var eyeToggleSection: AdjustmentSection? {
        guard let section = panel.adjustmentSection, section.supportsEyeToggle else { return nil }
        return section
    }
    private var geometryToolsActive: Bool {
        activeToolPanel == .geometry && !session.state.suspendedSections.contains(.geometry)
    }
    private var maskGuidesContext: String? {
        guard let tool = activeToolPanel,
              [.light, .color, .curve, .colorTools, .effects, .detail].contains(tool),
              let mask = session.selectedMask, mask.isVisible,
              let component = session.selectedMaskComponent else { return nil }
        switch component.shape {
        case .radial, .linear: return "\(tool.rawValue)-\(mask.id)-\(component.id)"
        default: return nil
        }
    }
    private var showsFullPage: Bool { controlsVisible && [.exif, .help, .settings].contains(panel) }
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private let photoInformationHeight: CGFloat = 44

    init() {
        #if DEBUG
        if let option = CommandLine.arguments.firstIndex(of: "--app-store-panel"),
           CommandLine.arguments.indices.contains(option + 1),
           let panel = Panel(rawValue: CommandLine.arguments[option + 1]) {
            _panel = State(initialValue: panel)
            _controlsVisible = State(initialValue: true)
            if CommandLine.arguments.contains("--app-store-1.3") {
                if panel == .color { _selectedColorParameter = State(initialValue: Adjustment.vibrance.rawValue) }
                if panel == .curve { _curveSelectedPoint = State(initialValue: 1) }
            }
        }
        #endif
    }

    private var activeDLCSettings: DarkenLightenCenterSettings? {
        guard activeToolPanel == .creative, !session.bypassCreative,
              !session.state.suspendedSections.contains(.creative),
              let effect = session.state.creative.effects.first(where: { $0.id == selectedCreativeEffectID }),
              effect.maskID == nil || !session.state.suspendedSections.contains(.masks),
              effect.kind == .darkenLightenCenter, effect.enabled, effect.opacity > 0 else { return nil }
        return DarkenLightenCenterSettings(effect: effect)
    }
    private var editorContent: some View {
        VStack(spacing: 0) {
            header.dimsDuringAdjustment()
            if let result = session.result {
                GeometryReader { available in
                    let landscape = windowLandscape ?? (available.size.width > available.size.height)
                    VStack(spacing: 0) {
                        if showsFullPage {
                            editorControls(result)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.black)
                                .accessibilityIdentifier("editor-full-page")
                        } else {
                        EditorWorkspaceLayout(landscape: landscape,
                                              isPhone: UIDevice.current.userInterfaceIdiom == .phone,
                                              isPad: isPad,
                                              controlsSide: controlsSideRaw,
                                              direction: layoutDirection,
                                              portraitControlsHeight: portraitControlContentHeight + portraitPhotoInformationHeight,
                                              overlayOnly: !controlsVisible) {
                PhotoCanvas(result: result, comparisonImage: session.comparisonImage, clippingOverlay: activeClippingOverlay(for: result.image),
                            onClippingOverlayAppear: {
                                // Test-only accessibility counter: proves the photo overlay
                                // appeared during an XCTest press without persisting UI state.
                                if ProcessInfo.processInfo.arguments.contains("-ui-testing-clipping") {
                                    clippingActivationCount &+= 1
                                }
                            },
                            diagnosticGeneration: ProcessInfo.processInfo.arguments.contains("-ui-testing-landscape") ? session.generation : nil,
                            curveSampling: activeToolPanel == .curve && curveEyedropper && session.selectedMaskID == nil && curveSamplingBuffer != nil,
                            curveSampleLocation: curveSample?.location,
                            onCurveSample: { location in
                                if let value = curveSamplingBuffer?.sample(at: location) { curveSample = value }
                            },
                            depthFocusActive: activeToolPanel == .depthLens && session.state.depthLens?.enabled == true,
                            depthFocusPoint: CGPoint(x: session.state.depthLens?.focusX ?? 0.5, y: session.state.depthLens?.focusY ?? 0.5),
                            onDepthFocus: session.focusDepthLens,
                            lightingSettings: activeToolPanel == .lighting ? session.state.depthLighting : nil,
                            lightingSubjectMode: placingLightingSubject,
                            onLightingBegin: { session.beginInteraction(String(localized: "Lighting")) },
                            onLightingMove: { subject, point in
                                session.changeDepthLighting {
                                    if subject { $0.targetX = point.x; $0.targetY = point.y }
                                }
                            },
                            onLightingAngles: { azimuth, elevation in
                                session.changeDepthLighting {
                                    $0.azimuth = azimuth; $0.elevation = elevation
                                }
                            },
                            onLightingEnd: session.finishInteraction,
                            healingActive: (activeToolPanel == .beauty || activeToolPanel == .repair) && session.healingActive,
                            mixerCoverage: mixerCoverageRequest == nil ? nil : mixerCoverageImage,
                            mixerCoverageTitle: mixerZonesVisible ? mixerChannel.title : nil,
                            healingPaintZone: session.healingPaintZone,
                            onHealingPaint: session.paintHealing,
                            onHealingPaintEnd: session.endHealingStroke,
                            healingCorrections: session.healingCorrections,
                            pendingEraserObject: session.pendingEraserObject,
                            healingHiddenSources: Set(session.state.repairs.filter(\.usesInpainting).map(\.id)),
                            healingSelectedID: session.selectedHealingID,
                            healingGeometry: session.healingGeometry,
                            onHealingViewport: { session.healingViewportSize = $0 },
                            onHealingTap: session.healingTap,
                            onHealingSelect: { session.selectedHealingID = $0 },
                            onHealingBegin: { session.beginInteraction(String(localized: "Correction")) },
                            onHealingMove: { session.moveHealing($0, source: $1, visible: $2) },
                            onHealingEnd: session.finishHealingInteraction,
                            onPhotoTap: { showFullscreenPhoto = true },
                            showingOriginal: $session.showingOriginal,
                            dlcSettings: activeDLCSettings,
                            onDLCBegin: { session.beginInteraction("Move center") },
                            onDLCChange: { point in
                                guard let id = selectedCreativeEffectID else { return }
                                session.changeCreative("Move center") { stack in
                                    if let i = stack.effects.firstIndex(where: { $0.id == id }) {
                                        stack.effects[i]["centerX"] = point.x
                                        stack.effects[i]["centerY"] = point.y
                                    }
                                }
                            },
                            onDLCEnd: session.finishInteraction,
                            activeMask: session.selectedMask,
                            activeComponentID: session.selectedMaskComponentID,
                            maskGeometry: session.maskRenderGeometry,
                            showsMaskOverlay: activeToolPanel == .masks && !isAdjustingSelectedMask,
                            maskOutlineOnly: !maskOverlayVisible,
                            allowsMaskEditing: activeToolPanel == .masks,
                            maskGuidesContext: maskGuidesContext,
                            similaritySampling: activeToolPanel == .masks && session.similaritySampling,
                            onSimilaritySample: { point in Task { await session.sampleSimilarity(point) } },
                            brushMode: session.brushMode,
                            onBrushBegin: { session.beginBrushStroke(displayScale: $0) },
                            onBrushPoint: session.appendBrushPoint,
                            onBrushEnd: session.finishBrushStroke,
                            onMaskTransformBegin: { session.beginInteraction("Transform component") },
                            onMaskShapeChange: session.setSelectedMaskShape,
                            onMaskTransformEnd: session.finishInteraction,
                            showsGeometryGrid: geometryToolsActive,
                            geometrySettings: geometryToolsActive ? session.state.geometry : nil,
                            geometryCropActive: geometryToolsActive && geometryMode == .crop,
                            cropContextImage: cropContextImage,
                            cropContextError: cropContextError,
                            geometryPreviewPending: session.isRendering,
                            onGeometryBegin: session.beginInteraction,
                            onGeometryChange: session.setGeometry,
                            onGeometryEnd: session.finishInteraction)
                    .id(session.document?.id)
                    .frame(maxHeight: .infinity)
                    .background(.black)
                    .overlay {
                        if showHistogram && panel != .curve { HistogramView(histogram: result.histogram,
                                      imageSize: CGSize(width: result.image.width, height: result.image.height),
                                      diagnosticActivationCount: ProcessInfo.processInfo.arguments.contains("-ui-testing-clipping") ? clippingActivationCount : nil,
                                      onClippingPressChanged: { active in
                                          setClippingPress(active, image: result.image)
                                      })
                            .id(session.document?.id)
                        }
                    }
                    .overlay {
                        if activeToolPanel == .curve { curveOverlay(result) }
                    }
                    .overlay(alignment: .bottom) {
                        if session.isRendering && !session.isImporting && !photoLoading {
                            AnimatedLoadingMessage("Updating preview…", compact: true, delayMilliseconds: 500, inCapsule: true)
                                .padding(.bottom, 12)
                                .allowsHitTesting(false)
                        }
                    }
                editorControlColumn(result, landscape: landscape)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("editor-controls-column")
                    .opacity(controlsVisible ? 1 : 0)
                    .allowsHitTesting(controlsVisible)
                    .accessibilityHidden(!controlsVisible)
                    .clipped()
                        }
                        .frame(maxHeight: .infinity)
                        }
                        editorToolbar(landscape: landscape)
                    }
                    .onChange(of: landscape) { _, _ in session.finishInteraction() }
                }
            } else {
                Spacer()
                Image(systemName: "camera.aperture").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(.mint)
                Text("Light, your way.").font(.title2).padding(.top, 20)
                Text("Import a photo to get started.\nYour original stays intact, and your edits stay local.")
                    .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                importButtons
                Button("Settings", systemImage: "gearshape") { showSettingsSheet = true }.padding()
                Spacer()
            }
        }
        .background(Color(red: 0.055, green: 0.065, blue: 0.07))
    }

    var body: some View {
        editorContent
        .background {
            EditorWindowOrientationReader { windowLandscape = $0 }
                .accessibilityHidden(true)
        }
        .environment(\.adjustmentFocus,
                     AdjustmentFocusContext(activeID: focusedAdjustmentID,
                                            setActive: { focusedAdjustmentID = $0 }))
        .tint(.mint).preferredColorScheme(.dark)
        .accessibilityHidden(session.isImporting || photoLoading)
        .overlay {
            if session.isImporting || photoLoading {
                PhotoOpeningOverlay(opening: session.photoOpening ?? .original)
            }
        }
        .sheet(item: $exportPresentation, onDismiss: { exporter.close() }) { presentation in
            ExportView(request: presentation.request, controller: exporter, engine: session.exportEngine,
                       directlyToPhotos: presentation.directlyToPhotos,
                       includeMetadataByDefault: includeMetadataInExport)
        }
        .sheet(isPresented: $showLibrary) { LibraryView(session: session) }
        .fullScreenCover(isPresented: $showFullscreenPhoto) {
            if let result = session.result {
                FullscreenPhotoView(image: session.showingOriginal ? (session.comparisonImage ?? result.original) : result.image) {
                    showFullscreenPhoto = false
                }
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $selection, matching: .images, preferredItemEncoding: .current)
        .task(id: cropPreviewRequest) {
            cropContextImage = nil; cropContextError = nil
            guard let request = cropPreviewRequest else { return }
            do {
                let image = try await session.cropContextPreview(url: request.url, state: request.state,
                                                                bypassCreative: request.bypassCreative)
                try Task.checkCancellation()
                cropContextImage = image
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                cropContextError = error.localizedDescription
            }
        }
        .task { await session.restore() }
        .task { await presetController.load() }
        .task(id: selection) {
            guard let selection else { return }
            photoLoading = true
            defer { photoLoading = false; self.selection = nil }
            do {
                guard let photo = try await selection.loadTransferable(type: ImportedPhoto.self) else { throw PhotoError.unreadable }
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: photo.url.deletingLastPathComponent())
                    return
                }
                await session.importPhoto(at: photo.url, temporary: true)
            } catch { if !Task.isCancelled { session.error = error.localizedDescription } }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .rawImage], allowsMultipleSelection: false) { result in
            do {
                if let url = try result.get().first { Task { await session.importPhoto(at: url) } }
            } catch { session.error = error.localizedDescription }
        }
        .alert("Unable to finish", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: { Text(session.error ?? "") }
        .sheet(isPresented: $showSettingsSheet) {
            NavigationStack { editorSettings.navigationTitle("Settings")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { showSettingsSheet = false } } }
            }.preferredColorScheme(.dark)
        }
        .onChange(of: showHistogram) { _, shown in if !shown { clippingPressed = false; clippingRequest += 1; clippingOverlay = nil; clippingSource = nil } }
        .onOpenURL { url in Task { await importSharedItem(at: url) } }
        .onChange(of: visiblePanels) { _, tabs in if !tabs.contains(panel) { selectPanel(tabs.first ?? .settings) } }
        .onAppear {
            if !helpFirstApplied {
                // Apply the new position once; subsequent user reordering stays available.
                if !tabOrder.isEmpty {
                    let order = [.help] + EditorTabPreferences.ordered(tabOrder).filter { $0 != .help }
                    tabOrder = EditorTabPreferences.encode(order.map(\.rawValue))
                }
                let hidden = EditorTabPreferences.hidden(hiddenTabs).subtracting([Panel.help.rawValue])
                hiddenTabs = EditorTabPreferences.encode(hidden.sorted())
                helpFirstApplied = true
            }
            if !visiblePanels.contains(panel) { panel = visiblePanels.first ?? .settings }
            if panel == .curve { curveEditMode = true }
            session.setMaskEditingPreview(activeToolPanel == .masks)
        }
        .onChange(of: panel) { _, newPanel in
            session.closeHealing()
            if newPanel != .colorTools { gradingWheelRange = nil }
            session.setMaskEditingPreview(controlsVisible && newPanel == .masks)
            if newPanel == .beauty { Task { await session.analyzeBeautyFaces() } }
            if newPanel == .curve { curveEditMode = true }
            else { curveEditMode = false; curveEyedropper = false
                curveSelectedPoint = nil; curveSample = nil; curveSamplingBuffer = nil }
        }
        .onChange(of: controlsVisible) { _, visible in
            session.setMaskEditingPreview(visible && panel == .masks)
            if !visible {
                focusedAdjustmentID = nil
                curveEyedropper = false
                gradingWheelRange = nil
                session.finishInteraction()
                session.closeHealing()
            }
        }
        .onChange(of: session.document?.id) { _, _ in
            aiController.documentChanged()
            gradingWheelRange = nil
            session.closeHealing()
            curveEditMode = panel == .curve; curveEyedropper = false
            curveSelectedPoint = nil
            curveSample = nil; curveSamplingBuffer = nil
            clearClippingOverlay()
            if panel == .beauty { Task { await session.analyzeBeautyFaces() } }
        }
        .onChange(of: session.state.geometry) { _, _ in
            if panel == .beauty { Task { await session.analyzeBeautyFaces() } }
        }
        .onChange(of: session.state.optics) { _, _ in
            if panel == .beauty { Task { await session.analyzeBeautyFaces() } }
        }
        .onChange(of: session.result.map { ObjectIdentifier($0.image) }) { _, _ in
            clippingOverlay = nil; clippingSource = nil; clippingRequest &+= 1
            if clippingPressed, let image = session.result?.image { setClippingPress(true, image: image) }
        }
        .onChange(of: session.selectedMaskID) { _, _ in
            focusedAdjustmentID = nil
            gradingWheelRange = nil
            curveSelectedPoint = nil
            curveEyedropper = false
            curveSample = nil
            curveSamplingBuffer = nil
        }
        .onDisappear { session.setMaskEditingPreview(false) }
        .onChange(of: session.repairModelInstalled) { _, installed in
            if installed { session.repairModelDidInstall() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if session.iCloudSyncEnabled { Task { await session.loadLibrary() } }
                return
            }
            // iOS can interrupt a UISlider without delivering touchUp/touchCancel
            // (Control Centre, app switcher, lock, incoming system UI). Never leave
            // the editor in its focused state, which hides the other controls.
            focusedAdjustmentID = nil
            session.flush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in session.memoryWarning() }
        .task(id: mixerCoverageRequest) {
            await updateMixerCoverage()
        }
        .onChange(of: activeToolPanel) { _, active in if active != .colorTools { mixerZonesVisible = false } }
        .onChange(of: colorToolsMode) { _, mode in
            if mode == .mixer { gradingWheelRange = nil }
            else { mixerZonesVisible = false }
        }
    }

    private func updateMixerCoverage() async {
        mixerCoverageImage = nil
        guard let request = mixerCoverageRequest else { return }
        do {
            let image = try await session.mixerCoverage(request)
            try Task.checkCancellation()
            if request == mixerCoverageRequest { mixerCoverageImage = image }
        } catch is CancellationError { } catch { session.error = error.localizedDescription }
    }

    private func sourceFormat(_ result: RenderResult) -> String {
        if result.isRAW { return "RAW" }
        let ext = URL(fileURLWithPath: session.document?.originalName ?? "").pathExtension.uppercased()
        return ext == "JPEG" ? "JPG" : ext.isEmpty ? "IMAGE" : ext
    }

    private func importSharedItem(at url: URL) async {
        let fileExtension = url.pathExtension.lowercased()
        let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        let isXMP = fileExtension == "xmp" || contentType?.identifier == "com.adobe.xmp"
        if isXMP {
            await presetController.importPreset(from: url)
            if presetController.lastImportedPresetName != nil { selectPanel(.presets) }
            return
        }

        let extensionType = fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)
        let isImage = contentType?.conforms(to: .image) == true
            || contentType?.conforms(to: .rawImage) == true
            || extensionType?.conforms(to: .image) == true
            || extensionType?.conforms(to: .rawImage) == true
        guard isImage else {
            session.error = String(localized: "Lumora can open image, RAW and XMP preset files.")
            return
        }
        await session.importPhoto(at: url)
    }

    private var showsPhotoInformation: Bool {
        ![Panel.creative, .repair, .ai, .depthLens, .lighting, .optics, .geometry, .masks, .presets, .exif, .help, .settings].contains(panel)
    }

    private var portraitControlContentHeight: CGFloat {
        let base: CGFloat = switch panel {
        case .effects: 112
        case .light, .color: 154
        case .detail: 118
        case .curve: 272
        case .colorTools: gradingWheelRange == nil ? 264 : 280
        case .geometry: 220
        default: 252
        }
        return base + (isPad ? AdjustmentRulerMetrics.tabletHeight - AdjustmentRulerMetrics.compactHeight : 0)
    }

    private var portraitPhotoInformationHeight: CGFloat {
        showsPhotoInformation || eyeToggleSection != nil ? photoInformationHeight : 0
    }

    private func editorControlColumn(_ result: RenderResult, landscape: Bool) -> some View {
        VStack(spacing: 0) {
            if showsPhotoInformation {
                photoInformation(result)
            } else if let section = eyeToggleSection {
                HStack {
                    Text(panel.title).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    effectVisibilityButton(section)
                }
                .padding(.horizontal, 12)
                .dimsDuringAdjustment()
            }
            editorControls(result)
                .environment(\.usesSideControlLayout, landscape)
                .frame(height: landscape ? nil : portraitControlContentHeight)
                .frame(maxHeight: landscape ? .infinity : nil)
                .background(.black)
                .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }

    private func photoInformation(_ result: RenderResult) -> some View {
        HStack(spacing: 6) {
            Text(URL(fileURLWithPath: session.document?.originalName ?? "Photo")
                .deletingPathExtension().lastPathComponent)
                .lineLimit(1).truncationMode(.middle)
                .layoutPriority(-1)
            activeLayerMenu
            Spacer(minLength: 0)
            Text("\(sourceFormat(result)) · \(result.sourceWidth) × \(result.sourceHeight)").fixedSize()
            if let section = eyeToggleSection { effectVisibilityButton(section) }
        }
        .font(.caption2).foregroundStyle(.secondary)
        .padding(.horizontal, 12).frame(minHeight: photoInformationHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photo-information")
        .dimsDuringAdjustment()
    }

    private func effectVisibilityButton(_ section: AdjustmentSection) -> some View {
        let suspended = session.state.suspendedSections.contains(section)
        return Button {
            session.toggleSection(section)
        } label: {
            Image(systemName: suspended ? "eye.slash" : "eye")
                .font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(suspended ? Color.orange : Color.mint)
        .accessibilityLabel(suspended ? String(localized: "Enable tab effect") : String(localized: "Suspend tab effect"))
        .accessibilityValue(suspended ? String(localized: "Effect suspended") : String(localized: "Effect enabled"))
        .accessibilityIdentifier("tab-effect-visibility")
    }

    private func editorToolbar(landscape: Bool) -> some View {
        let separatesControls = isPad && controlsVisible && !showsFullPage
        return Group {
            if landscape { landscapeToolbar } else { toolBar().dimsDuringAdjustment() }
        }
        .padding(.top, separatesControls ? 8 : 0)
        .background {
            if separatesControls { Color(red: 0.055, green: 0.065, blue: 0.07) }
        }
        .overlay(alignment: .top) {
            if separatesControls { Divider().overlay(.white.opacity(0.12)).allowsHitTesting(false) }
        }
    }

    private var landscapeToolbar: some View {
        ZStack(alignment: .trailing) {
            toolBar(trailingInset: 56)
            Button {
                controlsSideRaw = controlsSide == .leading
                    ? ControlsSide.trailing.rawValue : ControlsSide.leading.rawValue
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Switch controls side")
            .accessibilityValue(controlsSide == .leading ? "Leading" : "Trailing")
            .accessibilityIdentifier("controls-side-switch")
            .opacity(showsFullPage ? 0 : 1)
            .allowsHitTesting(!showsFullPage)
            .accessibilityHidden(showsFullPage)
            .padding(.trailing, 6)
            .background(.black)
        }
        .frame(maxWidth: .infinity)
        .dimsDuringAdjustment()
    }

    private func activeClippingOverlay(for image: CGImage) -> CGImage? {
        guard clippingPressed, let clippingSource, clippingSource === image else { return nil }
        return clippingOverlay
    }

    private func setClippingPress(_ active: Bool, image: CGImage) {
        clippingPressed = active
        clippingRequest &+= 1
        guard active else { return }
        if let clippingSource, clippingSource === image, clippingOverlay != nil { return }
        clippingOverlay = nil; clippingSource = nil
        let request = clippingRequest
        Task { @MainActor in
            let mask = await Task.detached(priority: .userInitiated) {
                HistogramClippingOverlay.make(from: image)
            }.value
            guard clippingPressed, clippingRequest == request,
                  let current = session.result?.image, current === image else { return }
            clippingSource = image
            clippingOverlay = mask
        }
    }

    private func clearClippingOverlay() {
        clippingPressed = false
        clippingOverlay = nil
        clippingSource = nil
        clippingRequest &+= 1
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("LUMORA✨").font(.system(.subheadline, design: .rounded)).tracking(3)
                .lineLimit(1).minimumScaleFactor(0.8)
            Spacer()
            if session.result != nil {
                HStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button { showPhotos = true } label: {
                            Image(systemName: "photo.badge.plus")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Import from Photos")
                        .accessibilityIdentifier("header-photos")
                        Button { showLibrary = true } label: {
                            Image(systemName: "folder")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Open library")
                        .accessibilityIdentifier("header-library")
                    }
                    .padding(.trailing, 8)
                    Button(action: session.undo) { Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44) }
                        .disabled(!session.history.canUndo).accessibilityLabel("Undo")
                    Button(action: session.redo) { Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44) }
                        .disabled(!session.history.canRedo).accessibilityLabel("Redo")
                    Button { showHeaderOptions = true } label: {
                        ZStack {
                            Rectangle().fill(Color(red: 0.055, green: 0.065, blue: 0.07))
                            Image(systemName: "ellipsis.circle")
                        }
                        .frame(width: 44, height: 48)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Import and options")
                    .accessibilityIdentifier("header-options")
                    .confirmationDialog("Options", isPresented: $showHeaderOptions, titleVisibility: .hidden) {
                        Button("Settings", systemImage: "gearshape") { selectPanel(.settings) }
                            .accessibilityIdentifier("open-editor-settings")
                        Button("Library", systemImage: "folder") { showLibrary = true }
                        Button("Photos", systemImage: "photo.badge.plus") { showPhotos = true }
                        Button("Export", systemImage: "square.and.arrow.up") {
                            presentExport(directlyToPhotos: false)
                        }
                            .accessibilityIdentifier("header-option-export")
                        Button("Export to Photos", systemImage: "photo.badge.arrow.down") {
                            presentExport(directlyToPhotos: true)
                        }
                        .accessibilityIdentifier("header-option-export-photos")
                        Button("Files", systemImage: "doc.badge.plus") { showFiles = true }
                        Button("Reset settings", systemImage: "arrow.counterclockwise", action: session.resetAll)
                        Button("Cancel", role: .cancel) {}
                    }
                }
            }
        }.padding(.horizontal, 12)
    }
    private func presentExport(directlyToPhotos: Bool) {
        guard !exporter.isBusy, let request = session.exportRequest() else { return }
        if !directlyToPhotos { exporter.settings.includeMetadata = includeMetadataInExport }
        exportPresentation = ExportPresentation(request: request, directlyToPhotos: directlyToPhotos)
    }

    private var importButtons: some View {
        HStack(spacing: 8) {
            welcomeImportButton("Library", symbol: "folder") { showLibrary = true }
                .accessibilityIdentifier("library-open")
            welcomeImportButton("Photos", symbol: "photo.badge.plus", prominent: true) { showPhotos = true }
            welcomeImportButton("Files", symbol: "doc.badge.plus") { showFiles = true }
        }
        .padding(.horizontal, 16)
    }

    private func welcomeImportButton(_ title: LocalizedStringKey, symbol: String,
                                     prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.caption)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(WelcomeImportButtonStyle(prominent: prominent))
    }

    private var activeLayerMenu: some View {
        Menu {
            Button {
                selectQuickLayer(nil)
            } label: {
                Label("Whole photo",
                      systemImage: session.selectedMaskID == nil ? "checkmark" : "rectangle.fill")
            }
            .accessibilityIdentifier("quick-layer-base")
            if !session.state.masks.isEmpty { Divider() }
            ForEach(Array(session.state.masks.enumerated()), id: \.element.id) { index, mask in
                Button {
                    selectQuickLayer(mask.id)
                } label: {
                    Label(mask.name,
                          systemImage: mask.id == session.selectedMaskID
                              ? "checkmark"
                              : (mask.isVisible ? "circle.fill" : "eye.slash"))
                }
                .accessibilityIdentifier("quick-layer-mask-\(index)")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: session.selectedMaskID == nil ? "rectangle.fill" : "circle.dashed")
                Text(session.activeLayerName).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 44)
            .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel("Active layer")
        .accessibilityValue(session.activeLayerName)
        .accessibilityIdentifier("active-layer")
    }

    private func selectQuickLayer(_ id: UUID?) {
        focusedAdjustmentID = nil
        if let id {
            session.selectMask(id)
            if panel == .optics || panel == .geometry { panel = .light }
        } else {
            session.selectBaseLayer()
        }
    }

    @ViewBuilder private func editorControls(_ result: RenderResult) -> some View {
        switch panel {
        case .curve:
            VStack(spacing: 4) {
                CurveChannelControls(channel: $curveChannel, collapsed: $curveCollapsed) {
                    session.finishInteraction()
                    curveSelectedPoint = nil
                    curveSample = nil
                }
                AutoCorrectionControls(session: session, module: .curves)
                CurvePointControls(curves: session.activeState.curves,
                                   channel: curveChannel,
                                   selected: $curveSelectedPoint,
                                   eyedropper: $curveEyedropper,
                                   eyedropperAvailable: session.selectedMaskID == nil,
                                   onClearSample: { curveSample = nil },
                                   onBegin: session.beginInteraction,
                                   onChange: session.setCurve,
                                   onEnd: session.finishInteraction)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        case .colorTools:
            ColorToolsView(mixer: session.activeState.colorMixer,
                           grading: session.activeState.colorGrading,
                           onBegin: session.beginInteraction,
                           onMixerChange: session.setMixer,
                           onGradingChange: session.setGrading,
                           onEnd: session.finishInteraction,
                           mode: $colorToolsMode, channel: $mixerChannel, showsZones: $mixerZonesVisible,
                           editingRange: $gradingWheelRange,
                           preparingZones: mixerCoverageRequest != nil && mixerCoverageImage == nil)
        case .creative:
            CreativeEffectsView(session: session, selected: $selectedCreativeEffectID)
        case .effects:
            effectsControls
        case .lighting:
            DepthLightingView(session: session, placingSubject: $placingLightingSubject)
        case .depthLens:
            DepthLensView(session: session)
        case .detail:
            DetailView(settings: session.activeState.detail,
                       onBegin: session.beginInteraction,
                       onChange: session.setDetail,
                       onEnd: session.finishInteraction,
                       onReset: session.resetDetail)
        case .beauty:
            BeautyView(session: session, settings: session.state.beauty,
                       faceCount: session.beautyFaceCount,
                       isAnalyzing: session.isAnalyzingBeauty,
                       debugMasks: session.beautyDebugMasks,
                       onPreset: session.applyBeautyPreset,
                       onBegin: session.beginInteraction,
                       onChange: session.setBeauty,
                       onV2Change: session.setBeautyV2,
                       onEnd: session.finishInteraction,
                       onReset: session.resetBeauty)
        case .repair:
            SmartEraserView(session: session)
        case .ai:
            AIImageView(session: session, controller: aiController)
        case .optics:
            OpticsView(settings: session.state.optics, availability: result.optics, isRAW: result.isRAW,
                       onProfileChange: session.setProfileCorrection,
                       onBegin: session.beginInteraction,
                       onChange: session.setOptics,
                       onEnd: session.finishInteraction,
                       onReset: session.resetOptics)
        case .geometry:
            GeometryView(mode: $geometryMode, settings: session.state.geometry,
                         onRotate: session.rotateGeometry,
                         onFlip: session.toggleGeometryFlip,
                         onAspect: session.setCropAspect,
                         onAutoStraighten: { Task { await session.autoStraighten() } },
                         onAutoPerspective: { Task { await session.autoPerspective() } },
                         isAnalyzing: session.isAnalyzingGeometry,
                         onBegin: session.beginInteraction,
                         onChange: session.setGeometry,
                         onEnd: session.finishInteraction,
                         onResetAdjustment: session.resetGeometry,
                         onResetAll: session.resetGeometry)
        case .masks:
            MasksView(sourceImage: session.result?.image,
                      masks: session.state.masks,
                      selectedMaskID: session.selectedMaskID,
                      selectedComponentID: session.selectedMaskComponentID,
                      brushMode: session.brushMode,
                      onSelectBase: session.selectBaseLayer,
                      onSelectMask: session.selectMask,
                      onSelectComponent: session.selectMaskComponent,
                      onComponentOperation: session.setSelectedMaskComponentOperation,
                      onMoveComponent: session.moveSelectedMaskComponent,
                      onDeleteComponent: session.deleteSelectedMaskComponent,
                      onBrushMode: { session.brushMode = $0 },
                      similaritySampling: session.similaritySampling,
                      onSimilaritySampling: session.toggleSimilaritySampling,
                      onSimilarityConnected: session.setSimilarityConnected,
                      onCreate: session.createMask,
                      onAddComponent: session.addMaskComponent,
                      onGenerate: { kind, operation in
                          Task { await session.generateSmartMask(kind, operation: operation) }
                      },
                      onMagicMask: session.commitMagicMask,
                      isGenerating: session.isGeneratingMask,
                      onDelete: session.deleteSelectedMask,
                      onRename: session.renameSelectedLayer,
                      overlayVisible: maskOverlayVisible,
                      onToggleVisibility: { maskOverlayVisible.toggle() },
                      onOpacity: session.setSelectedLayerOpacity,
                      onMove: session.moveSelectedLayer,
                      onInvert: session.toggleMaskInversion,
                      onBegin: session.beginInteraction,
                      onParameter: session.setMaskParameter,
                      onEnd: session.finishInteraction)
        case .presets:
            PresetsView(session: session, controller: presetController, state: session.state, onApply: session.applyPreset)
        case .exif:
            EXIFMetadataView(sourceURL: session.originalURL)
        case .help:
            EditorHelpView()
        case .settings:
            editorSettings
        case .light, .color:
            controls
        }
    }

    private var editorSettings: some View {
        EditorSettingsView(session: session, showHistogram: $showHistogram,
                           includeMetadataInExport: $includeMetadataInExport, tabOrder: $tabOrder,
                           hiddenTabs: $hiddenTabs, sortTabsByRecentUse: $sortTabsByRecentUse,
                           recentTabs: $recentTabs)
    }

    private var controls: some View {
        VStack(spacing: 5) {
            AutoCorrectionControls(session: session, module: panel == .light ? .light : .color)
                .padding(.horizontal, 8)
            LinearAdjustmentControl(parameters: scalarParameters,
                                    selectedID: panel == .light ? $selectedLightParameter : $selectedColorParameter,
                                    onBegin: { parameter in
                                        if let adjustment = Adjustment(rawValue: parameter.id) { session.beginInteraction(adjustment) }
                                    },
                                    onChange: { parameter, value in
                                        if let adjustment = Adjustment(rawValue: parameter.id) { session.set(adjustment, to: value) }
                                    },
                                    onEnd: session.finishInteraction,
                                    onReset: { parameter in
                                        if let adjustment = Adjustment(rawValue: parameter.id) { session.reset(adjustment) }
                                    })
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    private var scalarParameters: [LinearAdjustmentParameter] {
        (panel == .light ? Adjustment.light : Adjustment.color).map { adjustment in
            LinearAdjustmentParameter(id: adjustment.rawValue, title: adjustment.title,
                                      value: session.activeState[adjustment], range: adjustment.range,
                                      step: adjustment.step, precision: adjustment == .exposure ? 2 : 0,
                                      unit: adjustment == .exposure ? " EV" : "", resetValue: 0)
        }
    }

    private func curveOverlay(_ result: RenderResult) -> some View {
        CurveOverlayCard(curves: session.activeState.curves, histogram: result.histogram,
                         channel: $curveChannel, eyedropper: $curveEyedropper,
                         selectedPoint: $curveSelectedPoint, sample: curveSample,
                         eyedropperAvailable: session.selectedMaskID == nil,
                         onClearSample: { curveSample = nil },
                         onBegin: { session.beginInteraction($0) },
                         onChange: session.setCurve, onEnd: session.finishInteraction,
                         collapsed: $curveCollapsed)
        .task(id: curveEyedropper ? session.generation : -1) {
            guard curveEyedropper, session.selectedMaskID == nil else {
                curveSamplingBuffer = nil; curveSample = nil; return
            }
            curveSamplingBuffer = try? CurveSamplingBuffer.prepare(original: result.original, state: session.state.renderingState)
        }
    }
    private func toolBar(trailingInset: CGFloat = 0) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(visiblePanels, id: \.self) { item in
                        tabButton(item)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 12 + trailingInset)
            }
            .onScrollGeometryChange(for: TabScrollEdges.self) { geometry in
                TabScrollEdges(hasPrevious: geometry.visibleRect.minX > 1,
                               hasNext: geometry.visibleRect.maxX < geometry.contentSize.width - 1)
            } action: { _, edges in
                tabScrollEdges = edges
            }
            .overlay(alignment: .leading) {
                if tabScrollEdges.hasPrevious { tabScrollHint(previous: true) }
            }
            .overlay(alignment: .trailing) {
                if tabScrollEdges.hasNext {
                    tabScrollHint(previous: false).padding(.trailing, trailingInset)
                }
            }
            .onChange(of: panel) { _, selected in
                guard visiblePanels.contains(selected) else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(selected, anchor: .center) }
            }
            .onChange(of: visiblePanels) { _, tabs in
                if tabs.contains(panel) { proxy.scrollTo(panel, anchor: .center) }
            }
            .onAppear {
                #if DEBUG
                if CommandLine.arguments.contains("--app-store-1.3") { proxy.scrollTo(panel, anchor: .center) }
                #endif
            }
        }
        .accessibilityIdentifier("tools-toolbar")
        .padding(.vertical, 2).background(.black.opacity(0.3))
    }

    private func tabScrollHint(previous: Bool) -> some View {
        Image(systemName: previous ? "chevron.left" : "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.mint.opacity(0.85))
            .frame(width: 28, height: 52)
            .background {
                LinearGradient(colors: [.black.opacity(0.95), .black.opacity(0)],
                               startPoint: previous ? .leading : .trailing,
                               endPoint: previous ? .trailing : .leading)
            }
            .flipsForRightToLeftLayoutDirection(true)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func tabButton(_ item: Panel) -> some View {
        let selected = controlsVisible && panel == item
        let modified = item == .ai ? session.state.aiImage != nil
            : item.adjustmentSection.map { session.state.hasAdjustments(in: $0, includingMasks: true) } ?? false
        let suspended = switch item {
        case .lighting: modified && session.state.depthLighting?.enabled == false
        case .depthLens: modified && session.state.depthLens?.enabled == false
        default: item.adjustmentSection.map { session.state.suspendedSections.contains($0) } ?? false
        }
        return Button {
            if selected {
                controlsVisible = false
            } else {
                openTab(item)
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .overlay(alignment: .topTrailing) {
                        if modified || suspended {
                            Circle().fill(suspended ? Color.orange : Color.mint).frame(width: 5, height: 5)
                                .offset(x: 7, y: -2).accessibilityHidden(true)
                        }
                    }
                Text(item.title)
                    .font(.caption2.weight(.medium))
                    .fixedSize(horizontal: true, vertical: false)
            }
                .padding(.horizontal, 8)
                .frame(minWidth: 52, minHeight: 52)
                .background(selected ? Color.mint.opacity(0.09) : .clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .foregroundStyle(selected ? .mint : .secondary)
        .id(item)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(suspended ? String(localized: "Effect suspended")
                            : modified ? String(localized: "Adjustments applied") : String(localized: "No adjustments"))
        .accessibilityIdentifier("editor-tab-\(item.rawValue)")
        .contextMenu {
            Section("Open a tab") {
                ForEach(visiblePanels, id: \.self) { candidate in
                    Button { openTab(candidate) } label: {
                        Label(candidate.title, systemImage: candidate.symbol)
                    }
                    .accessibilityIdentifier("tab-select-\(candidate.rawValue)")
                }
            }
            Divider()
            Button("Manage tabs…", systemImage: "list.bullet") { selectPanel(.settings) }
        }
    }
    private func openTab(_ item: Panel) {
        if item != .help && item != .settings {
            let updated = EditorTabPreferences.recordingUse(of: item, in: recentTabs)
            if recentTabs != updated { recentTabs = updated }
        }
        selectPanel(item)
    }
    private func selectPanel(_ item: Panel) {
        focusedAdjustmentID = nil
        if item == .lighting || item == .depthLens || item == .optics || item == .geometry || item == .beauty || item == .repair || item == .ai || item == .exif { session.selectBaseLayer() }
        else { session.finishInteraction() }
        panel = item
        controlsVisible = true
    }
    private var isAdjustingSelectedMask: Bool {
        guard session.selectedMaskID != nil, let id = focusedAdjustmentID else { return false }
        if Adjustment(rawValue: id) != nil { return true }
        return id.hasPrefix("creative-")
            || id.hasPrefix("effect-")
            || id.hasPrefix("detail-")
            || id.hasPrefix("mixer-")
            || id.hasPrefix("grading-")
    }
    private var effectsControls: some View {
        ScrollView {
            LinearAdjustmentControl(parameters: effectParameters, selectedID: $selectedEffectParameter,
                onBegin: { parameter in
                    if parameter.id == EffectAdjustment.cinematicGlow.rawValue { session.selectBaseLayer() }
                    session.beginInteraction(parameter.title)
                },
                onChange: { parameter, value in
                    if parameter.id == DetailAdjustment.blur.rawValue { session.setDetail(.blur, to: value) }
                    else if let adjustment = EffectAdjustment(rawValue: parameter.id) { session.setEffect(adjustment, to: value) }
                }, onEnd: session.finishInteraction,
                onReset: { parameter in
                    if parameter.id == DetailAdjustment.blur.rawValue { session.resetDetail(.blur) }
                    else if let adjustment = EffectAdjustment(rawValue: parameter.id) { session.resetEffect(adjustment) }
                })
                .padding(.bottom, 12)
        }
        .accessibilityIdentifier("effects-controls")
    }
    private var effectParameters: [LinearAdjustmentParameter] {
        // Keep Blur's existing spatial instructions and sidecars unchanged;
        // its presentation and modified-tab indicator belong to Effects.
        EffectAdjustment.allCases.map { adjustment in
            let value = adjustment == .cinematicGlow
                ? session.state.effects.cinematicGlowIntensity
                : session.activeState.effects[adjustment]
            return LinearAdjustmentParameter(id: adjustment.rawValue, title: adjustment.title,
                value: value, range: adjustment.range, step: 1, precision: 0, resetValue: 0)
        } + [LinearAdjustmentParameter(id: DetailAdjustment.blur.rawValue, title: DetailAdjustment.blur.title,
              value: session.activeState.detail.blur, range: DetailAdjustment.blur.range,
              step: 1, precision: 0, resetValue: 0)]
    }

}

private struct FullscreenPhotoView: View {
    let image: CGImage
    let onDismiss: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onDismiss)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Full-screen photo")
            .accessibilityHint("Tap to return to the editor")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("fullscreen-photo")
        }
        .ignoresSafeArea()
        .background(.black)
        .statusBarHidden()
    }
}

private struct WelcomeImportButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(prominent ? Color.black : Color.mint)
            .background(Capsule().fill(Color.mint.opacity(prominent ? 1 : 0.16)))
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

/// Keeps the canvas in the same SwiftUI identity across rotations and side
/// switches, preserving its transient zoom and pan state.
private struct EditorWorkspaceLayout: Layout {
    let landscape: Bool
    let isPhone: Bool
    let isPad: Bool
    let controlsSide: String
    let direction: LayoutDirection
    let portraitControlsHeight: CGFloat
    let overlayOnly: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        if overlayOnly {
            subviews[0].place(at: bounds.origin,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.maxY),
                              proposal: ProposedViewSize(width: bounds.width, height: 0))
            return
        }
        if landscape {
            let desiredControlsWidth = isPad
                ? min(700, max(460, bounds.width * 0.51))
                : min(640, max(460, bounds.width * 0.47))
            let minimumPhotoWidth = min(220, bounds.width * 0.32)
            let maximumControlsWidth = isPhone ? bounds.width * 0.5 : bounds.width
            let controlsWidth = min(desiredControlsWidth,
                                    max(0, bounds.width - minimumPhotoWidth),
                                    maximumControlsWidth)
            let photoWidth = max(0, bounds.width - controlsWidth)
            let leadingIsLeft = direction == .leftToRight
            let controlsOnLeft = (controlsSide != "trailing") == leadingIsLeft
            let controlsX = controlsOnLeft ? bounds.minX : bounds.maxX - controlsWidth
            let photoX = controlsOnLeft ? bounds.minX + controlsWidth : bounds.minX
            subviews[0].place(at: CGPoint(x: photoX, y: bounds.minY),
                              proposal: ProposedViewSize(width: photoWidth, height: bounds.height))
            subviews[1].place(at: CGPoint(x: controlsX, y: bounds.minY),
                              proposal: ProposedViewSize(width: controlsWidth, height: bounds.height))
        } else {
            let controlsHeight = min(bounds.height, portraitControlsHeight)
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY),
                              proposal: ProposedViewSize(width: bounds.width,
                                                         height: max(0, bounds.height - controlsHeight)))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - controlsHeight),
                              proposal: ProposedViewSize(width: bounds.width, height: controlsHeight))
        }
    }
}
