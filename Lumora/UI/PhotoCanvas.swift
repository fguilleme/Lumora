import SwiftUI
import CoreImage

struct PhotoCanvas: View {
    let result: RenderResult
    var comparisonImage: CGImage? = nil
    var clippingOverlay: CGImage? = nil
    var onClippingOverlayAppear: () -> Void = {}
    var diagnosticGeneration: Int? = nil
    var curveSampling = false
    var curveSampleLocation: MaskPoint? = nil
    var onCurveSample: (MaskPoint) -> Void = { _ in }
    var depthFocusActive = false
    var depthFocusPoint = CGPoint(x: 0.5, y: 0.5)
    var onDepthFocus: (MaskPoint) -> Void = { _ in }
    var lightingSettings: DepthLightingSettings?
    var lightingSubjectMode = true
    var onLightingBegin: () -> Void = {}
    var onLightingMove: (Bool, MaskPoint) -> Void = { _, _ in }
    var onLightingAngles: (Double, Double) -> Void = { _, _ in }
    var onLightingEnd: () -> Void = {}
    var healingActive = false
    var mixerCoverage: CGImage?
    var mixerCoverageTitle: String?
    var healingPaintZone = false
    var onHealingPaint: (MaskPoint) -> Void = { _ in }
    var onHealingPaintEnd: () -> Void = {}
    var healingCorrections: [ManualBlemishCorrection] = []
    var pendingEraserObject: ManualBlemishCorrection?
    var healingHiddenSources: Set<UUID> = []
    var healingSelectedID: UUID?
    var healingGeometry: HealingGeometry?
    var onHealingViewport: (CGSize) -> Void = { _ in }
    var onHealingTap: (MaskPoint) -> Void = { _ in }
    var onHealingSelect: (UUID) -> Void = { _ in }
    var onHealingBegin: () -> Void = {}
    var onHealingMove: (UUID, Bool, MaskPoint) -> Void = { _, _, _ in }
    var onHealingEnd: () -> Void = {}
    var onPhotoTap: () -> Void = {}
    @Binding var showingOriginal: Bool
    let dlcSettings: DarkenLightenCenterSettings?
    let onDLCBegin: () -> Void
    let onDLCChange: (CGPoint) -> Void
    let onDLCEnd: () -> Void
    let activeMask: LocalMask?
    let activeComponentID: UUID?
    var maskGeometry: MaskRenderGeometry? = nil
    let showsMaskOverlay: Bool
    var maskOutlineOnly = false
    let allowsMaskEditing: Bool
    /// A new context reveals gradient handles briefly outside the Masks tool.
    /// This is presentation state, never part of the saved mask or renderer.
    var maskGuidesContext: String? = nil
    var similaritySampling = false
    var onSimilaritySample: (MaskPoint) -> Void = { _ in }
    let brushMode: BrushMode
    let onBrushBegin: (CGFloat) -> Void
    let onBrushPoint: (MaskPoint) -> Void
    let onBrushEnd: () -> Void
    let onMaskTransformBegin: () -> Void
    let onMaskShapeChange: (MaskShape) -> Void
    let onMaskTransformEnd: () -> Void
    let showsGeometryGrid: Bool
    let geometrySettings: GeometrySettings?
    var geometryCropActive = false
    var cropContextImage: CGImage?
    var cropContextError: String?
    var geometryPreviewPending = false
    let onGeometryBegin: (String) -> Void
    let onGeometryChange: (GeometryAdjustment, Double) -> Void
    let onGeometryEnd: () -> Void
    @State private var zoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @GestureState private var magnification: CGFloat = 1
    @GestureState private var translation = CGSize.zero
    @GestureState private var pressing = false
    @State private var dlcDragging = false
    @State private var brushActive = false
    @State private var brushLocation: CGPoint?
    @State private var liveBrushStroke: [MaskPoint] = []
    @State private var liveBrushPreviewVisible = false
    @State private var liveBrushMode: BrushMode?
    @State private var lightingGuidesVisible = true
    @State private var maskGuidesVisible = false
    @State private var maskGuidesDragging = false
    @State private var maskGuidesReveal = 0
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private struct MaskGuideLifetime: Equatable {
        var context: String?
        var reveal: Int
        var dragging: Bool
        var voiceOver: Bool
    }

    private var hasTransientMaskGuides: Bool {
        guard maskGuidesContext != nil, activeMask?.isVisible == true,
              let component = activeComponent else { return false }
        switch component.shape {
        case .radial, .linear: return true
        default: return false
        }
    }

    private var activeComponent: MaskComponent? {
        activeMask?.components.first { $0.id == activeComponentID }
    }
    private var isPainting: Bool {
        guard allowsMaskEditing, brushMode != .pan else { return false }
        guard let component = activeComponent else { return false }
        if case .brush = component.shape { return true }
        return false
    }
    private var activeBrush: BrushMask? {
        guard let component = activeComponent, case .brush(let brush) = component.shape else { return nil }
        return brush
    }

    private var hasTransformHandles: Bool {
        guard !similaritySampling else { return false }
        guard let component = activeComponent else { return false }
        if !allowsMaskEditing { return hasTransientMaskGuides && maskGuidesVisible }
        switch component.shape {
        case .linear, .radial, .similarity: return true
        default: return false
        }
    }

    var body: some View {
        if geometryCropActive, let settings = geometrySettings {
            GeometryCropCanvas(image: result.image, contextImage: cropContextImage,
                               error: cropContextError, settings: settings, isRendering: geometryPreviewPending,
                               onBegin: onGeometryBegin, onChange: onGeometryChange, onEnd: onGeometryEnd)
                .accessibilityIdentifier("photo-canvas")
        } else {
            standardCanvas
        }
    }

    private var standardCanvas: some View {
        GeometryReader { geometry in
            let image = showingOriginal || pressing ? (comparisonImage ?? result.original) : result.image
            let displayScale = min(6, max(1, zoom * magnification))
            let displayOffset = CGSize(width: offset.width + (zoom > 1 ? translation.width : 0),
                                       height: offset.height + (zoom > 1 ? translation.height : 0))
            ZStack {
                Image(decorative: image, scale: 1)
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay {
                    if let mixerCoverage, !showingOriginal && !pressing {
                        Image(decorative: mixerCoverage, scale: 1)
                            .resizable().aspectRatio(contentMode: .fit)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .allowsHitTesting(false)
                            .accessibilityLabel("Affected color areas")
                            .accessibilityIdentifier("mixer-areas-overlay")
                    }
                    if let clippingOverlay, !showingOriginal && !pressing {
                        Image(decorative: clippingOverlay, scale: 1)
                            .resizable().aspectRatio(contentMode: .fit)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .accessibilityLabel("Near-black and near-white areas in the SDR preview")
                            .accessibilityIdentifier("clipping-warning-overlay")
                            .allowsHitTesting(false)
                            .onAppear(perform: onClippingOverlayAppear)
                    }
                }
                .scaleEffect(displayScale)
                .offset(displayOffset)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .clipped()
                .overlay(alignment: .topTrailing) {
                    if let title = mixerCoverageTitle, mixerCoverage != nil, !showingOriginal && !pressing {
                        Text(String(format: NSLocalizedString("Areas · %@", comment: "Mixer coverage preview"), title))
                            .font(.caption.weight(.medium)).padding(8)
                            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                            .padding(8).allowsHitTesting(false)
                            .accessibilityIdentifier("mixer-areas-title")
                    }
                }
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .exclusively(before: SpatialTapGesture(count: 1))
                        .onEnded { gesture in
                            switch gesture {
                            case .first:
                                if !isPainting && !healingPaintZone { restoreZoom() }
                            case .second(let tap):
                                if similaritySampling {
                                    let size = CGSize(width: result.image.width, height: result.image.height)
                                    if let point = normalized(tap.location, viewSize: geometry.size, imageSize: size,
                                        displayScale: displayScale, displayOffset: displayOffset) { onSimilaritySample(point) }
                                    return
                                }
                                if hasTransientMaskGuides {
                                    let size = CGSize(width: result.image.width, height: result.image.height)
                                    guard normalized(tap.location, viewSize: geometry.size, imageSize: size,
                                        displayScale: displayScale, displayOffset: displayOffset) != nil else { return }
                                    // A tap only reveals the controls. Moving the mask
                                    // requires a subsequent drag on a visible handle.
                                    maskGuidesReveal &+= 1
                                    return
                                }
                                guard !allowsMaskEditing, !curveSampling, !healingPaintZone,
                                      geometrySettings == nil, dlcSettings == nil else { return }
                                let imageSize = CGSize(width: result.image.width, height: result.image.height)
                                guard let point = normalized(tap.location, viewSize: geometry.size,
                                                 imageSize: imageSize, displayScale: displayScale,
                                                 displayOffset: displayOffset) else { return }
                                if lightingSettings?.enabled == true {
                                    if lightingGuidesVisible { onLightingMove(lightingSubjectMode, point) }
                                    else { lightingGuidesVisible = true }
                                } else if depthFocusActive { onDepthFocus(point) } else if healingActive { onHealingTap(point) } else { onPhotoTap() }
                            }
                        }
                )
                // Attach comparison to the photo itself. Interactive overlays above
                // it keep their touches, so a held mask/crop handle stays draggable.
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.3, maximumDistance: 12)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .updating($pressing) { value, state, _ in
                            if !healingActive, case .second(true, _) = value { state = true }
                        }
                )
                .simultaneousGesture(DragGesture(minimumDistance: 8).updating($translation) { value, state, _ in
                    if zoom > 1 && !isPainting && !healingPaintZone && !dlcDragging && !curveSampling { state = value.translation }
                }.onEnded { value in
                    if zoom > 1 && !isPainting && !healingPaintZone && !dlcDragging && !curveSampling {
                        offset = bounded(CGSize(width: offset.width + value.translation.width,
                                                height: offset.height + value.translation.height), size: geometry.size)
                    }
                })
                .overlay(alignment: .topLeading) {
                    if showingOriginal || pressing {
                        Text("ORIGINAL").font(.caption.bold()).padding(8)
                            .background(.black.opacity(0.75), in: Capsule()).padding()
                    }
                }
                .overlay {
                    if let activeMask, showsMaskOverlay {
                        MaskOverlay(mask: activeMask, outlineOnly: maskOutlineOnly, maskGeometry: maskGeometry,
                                    imageSize: CGSize(width: result.image.width, height: result.image.height),
                                    displayScale: displayScale,
                                    displayOffset: displayOffset,
                                    activeComponentID: activeComponentID,
                                    liveBrushStroke: liveBrushPreviewVisible ? liveBrushStroke : [],
                                    liveBrushMode: liveBrushPreviewVisible ? liveBrushMode : nil,
                                    liveBrushInProgress: brushActive,
                                    onCommittedOverlayReady: {
                                        guard !brushActive else { return }
                                        liveBrushPreviewVisible = false
                                        liveBrushStroke = []
                                        liveBrushMode = nil
                                    })
                            .opacity(showsMaskOverlay && !showingOriginal && !pressing ? 1 : 0)
                            .accessibilityHidden(!showsMaskOverlay || showingOriginal || pressing)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if showsGeometryGrid && !showingOriginal && !pressing {
                        GeometryGrid(imageSize: CGSize(width: result.image.width,
                                                       height: result.image.height))
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if let geometrySettings, !showingOriginal && !pressing {
                        GeometryHandlesOverlay(settings: geometrySettings,
                                               imageSize: CGSize(width: result.image.width,
                                                                 height: result.image.height),
                                               onBegin: onGeometryBegin,
                                               onChange: onGeometryChange,
                                               onEnd: onGeometryEnd)
                    }
                }
                .overlay {
                    if isPainting && !showingOriginal {
                        Color.clear.contentShape(Rectangle())
                            .gesture(brushGesture(viewSize: geometry.size, displayScale: displayScale,
                                                  displayOffset: displayOffset))
                            .overlay {
                                if let brushLocation, let brush = activeBrush,
                                   let diameter = brushDiameter(brush, viewSize: geometry.size,
                                                               imageSize: CGSize(width: result.image.width,
                                                                                 height: result.image.height),
                                                               displayScale: displayScale) {
                                    Circle()
                                        .stroke(brushMode == .paint ? .red : .cyan, lineWidth: 2)
                                        .frame(width: diameter, height: diameter)
                                        .position(brushLocation)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .accessibilityLabel("Mask painting area")
                            .accessibilityHint(brushMode == .paint ? "Drag to paint" : "Drag to erase")
                    }
                }
                .overlay {
                    if healingActive, let map = healingGeometry, !showingOriginal {
                        HealingGuides(corrections: healingCorrections, selected: healingSelectedID, hiddenSources: healingHiddenSources,
                            pendingObject: pendingEraserObject, editingArea: healingPaintZone,
                            map: map, rect: sampledImageRect(viewSize: geometry.size,
                                imageSize: CGSize(width: result.image.width, height: result.image.height),
                                displayScale: displayScale, displayOffset: displayOffset),
                            onSelect: onHealingSelect, onBegin: onHealingBegin,
                            onMove: onHealingMove, onEnd: onHealingEnd)
                            .allowsHitTesting(!healingPaintZone)
                        if healingPaintZone {
                            Color.clear.contentShape(Rectangle())
                              .gesture(DragGesture(minimumDistance:0).onChanged { value in
                                if let point=normalized(value.location,viewSize:geometry.size,
                                  imageSize:CGSize(width:result.image.width,height:result.image.height),displayScale:displayScale,displayOffset:displayOffset) {onHealingPaint(point)}
                              }.onEnded {_ in onHealingPaintEnd()})
                              .accessibilityLabel("Target area")
                        }
                    }
                    if let lighting = lightingSettings, lighting.enabled, !showingOriginal, !pressing {
                        let rect = sampledImageRect(viewSize: geometry.size,
                            imageSize: CGSize(width: result.image.width, height: result.image.height),
                            displayScale: displayScale, displayOffset: displayOffset)
                        LightingRigOverlay(settings: lighting, rect: rect,
                            guidesVisible: $lightingGuidesVisible,
                            onBegin: onLightingBegin,
                            onTarget: { onLightingMove(true, $0) },
                            onAngles: onLightingAngles,
                            onEnd: onLightingEnd)
                    }
                    if depthFocusActive && !showingOriginal && !pressing {
                        let rect = sampledImageRect(viewSize: geometry.size,
                            imageSize: CGSize(width: result.image.width, height: result.image.height),
                            displayScale: displayScale, displayOffset: displayOffset)
                        Image(systemName: "scope").font(.system(size: 26)).foregroundStyle(.mint)
                            .position(x: rect.minX + rect.width * depthFocusPoint.x,
                                      y: rect.minY + rect.height * depthFocusPoint.y)
                            .allowsHitTesting(false)
                            .accessibilityLabel("Focus point")
                    }
                    if curveSampling && !showingOriginal {
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                if let point = normalized(value.location, viewSize: geometry.size,
                                    imageSize: CGSize(width: result.image.width, height: result.image.height),
                                    displayScale: displayScale, displayOffset: displayOffset) {
                                    onCurveSample(point)
                                }
                            })
                            .overlay {
                                if let curveSampleLocation {
                                    let rect = sampledImageRect(viewSize: geometry.size,
                                        imageSize: CGSize(width: result.image.width, height: result.image.height),
                                        displayScale: displayScale, displayOffset: displayOffset)
                                    Circle().stroke(.mint, lineWidth: 2).frame(width: 22, height: 22)
                                        .position(x: rect.minX + rect.width * curveSampleLocation.x,
                                                  y: rect.minY + rect.height * curveSampleLocation.y)
                                        .allowsHitTesting(false)
                                }
                            }
                            .accessibilityIdentifier("curve-photo-sampling")
                            .accessibilityLabel("Sample photo")
                            .accessibilityElement(children: .ignore)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Photo, \(showingOriginal || pressing ? "original" : "edited")")
                .accessibilityValue("Zoom \(Int((zoom * 100).rounded())) %" +
                    (diagnosticGeneration.map { " · generation \($0)" } ?? ""))
                .accessibilityIdentifier("photo-canvas")
                .accessibilityAction(named: "Compare with original") { showingOriginal.toggle() }
                .accessibilityAction(named: "Reset zoom") { restoreZoom() }
                if let component = activeComponent, hasTransformHandles,
                   !showingOriginal && !pressing {
                    MaskHandlesOverlay(component: component, map: maskGeometry?.mapping(component),
                                       imageSize: CGSize(width: result.image.width,
                                                         height: result.image.height),
                                       displayScale: displayScale,
                                       displayOffset: displayOffset,
                                       onBegin: {
                                           if hasTransientMaskGuides { maskGuidesDragging = true }
                                           onMaskTransformBegin()
                                       },
                                       onChange: onMaskShapeChange,
                                       onEnd: {
                                           onMaskTransformEnd()
                                           maskGuidesDragging = false
                                           maskGuidesReveal &+= 1
                                       })
                        .transition(.opacity)
                }
                // Sibling of the accessible image: its handle remains a separate element.
                if let dlcSettings, !showingOriginal && !pressing {
                    DLCCenterOverlay(settings: dlcSettings,
                        imageSize: CGSize(width: result.image.width, height: result.image.height),
                        zoom: displayScale, pan: displayOffset,
                        onBegin: { dlcDragging = true; onDLCBegin() }, onChange: onDLCChange,
                        onEnd: { onDLCEnd(); dlcDragging = false })
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .coordinateSpace(name: LightingRigOverlay.coordinateSpace)
            .onChange(of: sampledImageRect(viewSize: geometry.size,
                imageSize: CGSize(width: result.image.width, height: result.image.height),
                displayScale: displayScale, displayOffset: displayOffset).size, initial: true) { _, size in
                    onHealingViewport(size)
                }
            .contentShape(Rectangle())
            .gesture(MagnifyGesture().updating($magnification) { value, state, _ in if !healingPaintZone { state = value.magnification } }
                .onEnded { value in
                    guard !healingPaintZone else { return }
                    zoom = min(6, max(1, zoom * value.magnification))
                    offset = bounded(offset, size: geometry.size)
                })
        }
        .onChange(of: isPainting) { _, painting in if painting { showingOriginal = false } }
        .onChange(of: activeComponentID) { _, _ in
            brushActive = false
            brushLocation = nil
            liveBrushStroke = []
            liveBrushPreviewVisible = false
            liveBrushMode = nil
        }
        .onChange(of: hasTransformHandles) { _, editing in
            if editing { showingOriginal = false }
        }
        .onChange(of: geometrySettings != nil) { _, editing in
            if editing { zoom = 1; offset = .zero; showingOriginal = false }
        }
        .onChange(of: maskGuidesContext) { _, _ in
            if maskGuidesDragging {
                onMaskTransformEnd()
                maskGuidesDragging = false
            }
        }
        .task(id: MaskGuideLifetime(context: maskGuidesContext, reveal: maskGuidesReveal,
                                   dragging: maskGuidesDragging, voiceOver: voiceOverEnabled)) {
            guard hasTransientMaskGuides else { maskGuidesVisible = false; return }
            maskGuidesVisible = true
            // VoiceOver users need time to reach and manipulate each handle.
            guard !maskGuidesDragging, !voiceOverEnabled else { return }
            do { try await Task.sleep(for: .seconds(3.5)) }
            catch { return }
            guard !Task.isCancelled, !maskGuidesDragging else { return }
            withAnimation(.easeOut(duration: 0.25)) { maskGuidesVisible = false }
        }
        .onDisappear {
            if maskGuidesDragging { onMaskTransformEnd(); maskGuidesDragging = false }
        }
    }
    private func brushGesture(viewSize: CGSize, displayScale: CGFloat,
                              displayOffset: CGSize) -> some Gesture {
        TapGesture(count: 2).map { true }
        .exclusively(before: DragGesture(minimumDistance: 0))
        .onChanged { gesture in
            guard case .second(let value) = gesture else { return }
            if !brushActive {
                liveBrushStroke = []
                liveBrushMode = brushMode
                liveBrushPreviewVisible = true
                brushActive = true
                onBrushBegin(displayScale)
            }
            brushLocation = value.location
            if let point = normalized(value.location, viewSize: viewSize,
                                      imageSize: CGSize(width: result.image.width,
                                                        height: result.image.height),
                                      displayScale: displayScale,
                                      displayOffset: displayOffset) {
                let validated = point.validated
                if liveBrushStroke.last != validated {
                    liveBrushStroke.append(validated)
                    onBrushPoint(validated)
                }
            }
        }
        .onEnded { gesture in
            switch gesture {
            case .first:
                restoreZoom()
            case .second:
                if brushActive { onBrushEnd() }
            }
            brushActive = false
            brushLocation = nil
        }
    }

    private func restoreZoom() {
        zoom = 1
        offset = .zero
    }
    private func bounded(_ value: CGSize, size: CGSize) -> CGSize {
        let x = size.width * (zoom - 1) / 2, y = size.height * (zoom - 1) / 2
        return CGSize(width: min(x, max(-x, value.width)), height: min(y, max(-y, value.height)))
    }
    private func sampledImageRect(viewSize: CGSize, imageSize: CGSize,
                                  displayScale: CGFloat, displayOffset: CGSize) -> CGRect {
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: viewSize.width / 2 - fitted.width * displayScale / 2 + displayOffset.width,
                      y: viewSize.height / 2 - fitted.height * displayScale / 2 + displayOffset.height,
                      width: fitted.width * displayScale, height: fitted.height * displayScale)
    }
    private func normalized(_ location: CGPoint, viewSize: CGSize, imageSize: CGSize,
                            displayScale: CGFloat, displayOffset: CGSize) -> MaskPoint? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let transformed = CGRect(
            x: viewSize.width / 2 + ((viewSize.width - fitted.width) / 2 - viewSize.width / 2) * displayScale + displayOffset.width,
            y: viewSize.height / 2 + ((viewSize.height - fitted.height) / 2 - viewSize.height / 2) * displayScale + displayOffset.height,
            width: fitted.width * displayScale, height: fitted.height * displayScale)
        guard transformed.contains(location) else { return nil }
        return MaskPoint(x: (location.x - transformed.minX) / transformed.width,
                         y: (location.y - transformed.minY) / transformed.height)
    }
    private func brushDiameter(_ brush: BrushMask, viewSize: CGSize, imageSize: CGSize,
                               displayScale: CGFloat) -> CGFloat? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return min(fitted.width, fitted.height) * CGFloat(brush.size / 100)
    }
}

private struct GeometryHandlesOverlay: View {
    let settings: GeometrySettings
    let imageSize: CGSize
    let onBegin: (String) -> Void
    let onChange: (GeometryAdjustment, Double) -> Void
    let onEnd: () -> Void
    private let coordinateSpace = "geometry-handles"

    var body: some View {
        GeometryReader { geometry in
            let extent = fittedRect(geometry.size)
            let corners = perspectiveCorners(in: extent)
            ZStack {
                Path { path in
                    path.move(to: corners.topLeft)
                    path.addLine(to: corners.topRight)
                    path.addLine(to: corners.bottomRight)
                    path.addLine(to: corners.bottomLeft)
                    path.closeSubpath()
                }
                .stroke(.orange.opacity(0.9), style: StrokeStyle(lineWidth: 2, dash: [7, 4]))

                perspectiveHandle(.topLeft, position: corners.topLeft, extent: extent,
                                  identifier: "geometry-handle-perspective-top-left")
                perspectiveHandle(.topRight, position: corners.topRight, extent: extent,
                                  identifier: "geometry-handle-perspective-top-right")
                perspectiveHandle(.bottomRight, position: corners.bottomRight, extent: extent,
                                  identifier: "geometry-handle-perspective-bottom-right")
                perspectiveHandle(.bottomLeft, position: corners.bottomLeft, extent: extent,
                                  identifier: "geometry-handle-perspective-bottom-left")
            }
        }
        .coordinateSpace(name: coordinateSpace)
        .accessibilityElement(children: .contain)
    }

    private func perspectiveHandle(_ corner: GeometryPerspectiveCorner, position: CGPoint,
                                   extent: CGRect, identifier: String) -> some View {
        MaskDragHandle(position: position, color: .orange, identifier: identifier,
                       label: "Perspective corner", coordinateSpace: coordinateSpace,
                       onBegin: { onBegin("Direct perspective") }) { location in
            let correction = GeometryDirectManipulation.perspective(
                corner: corner, normalizedPoint: normalized(location, in: extent))
            onChange(.perspectiveVertical, correction.vertical)
            onChange(.perspectiveHorizontal, correction.horizontal)
        } onEnd: { onEnd() }
    }

    private func perspectiveCorners(in extent: CGRect) -> (topLeft: CGPoint, topRight: CGPoint,
                                                          bottomRight: CGPoint, bottomLeft: CGPoint) {
        let vertical = CGFloat(settings.perspectiveVertical / 100) * extent.width * 0.22
        let horizontal = CGFloat(settings.perspectiveHorizontal / 100) * extent.height * 0.22
        let topInset = max(0, vertical), bottomInset = max(0, -vertical)
        let rightInset = max(0, horizontal), leftInset = max(0, -horizontal)
        return (
            CGPoint(x: extent.minX + topInset, y: extent.minY + leftInset),
            CGPoint(x: extent.maxX - topInset, y: extent.minY + rightInset),
            CGPoint(x: extent.maxX - bottomInset, y: extent.maxY - rightInset),
            CGPoint(x: extent.minX + bottomInset, y: extent.maxY - leftInset)
        )
    }

    private func normalized(_ point: CGPoint, in extent: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - extent.minX) / max(1, extent.width))),
                y: min(1, max(0, (point.y - extent.minY) / max(1, extent.height))))
    }

    private func fittedRect(_ canvas: CGSize) -> CGRect {
        let imageRatio = imageSize.width / max(1, imageSize.height)
        let canvasRatio = canvas.width / max(1, canvas.height)
        let fitted: CGSize = imageRatio > canvasRatio
            ? CGSize(width: canvas.width, height: canvas.width / imageRatio)
            : CGSize(width: canvas.height * imageRatio, height: canvas.height)
        return CGRect(x: (canvas.width - fitted.width) / 2,
                      y: (canvas.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }
}

private struct MaskHandlesOverlay: View {
    let component: MaskComponent
    let map: MaskGeometry?
    let imageSize: CGSize
    let displayScale: CGFloat
    let displayOffset: CGSize
    let onBegin: () -> Void
    let onChange: (MaskShape) -> Void
    let onEnd: () -> Void
    private let coordinateSpace = "mask-handles"

    var body: some View {
        GeometryReader { geometry in
            let displayExtent = fittedRect(geometry.size)
            let extent = referenceRect(displayExtent)
            switch component.shape {
            case .linear(let linear):
                linearHandles(linear, extent: extent, displayExtent: displayExtent)
            case .radial(let radial):
                radialHandles(radial, extent: extent, displayExtent: displayExtent) { onChange(.radial($0)) }
            case .similarity(let similarity):
                ZStack {
                    let center = screenPoint(similarity.influence.center, in: extent)
                    ellipse(CGRect(x: center.x - extent.width * similarity.influence.radiusX,
                        y: center.y - extent.height * similarity.influence.radiusY,
                        width: extent.width * similarity.influence.radiusX * 2,
                        height: extent.height * similarity.influence.radiusY * 2), in: extent, to: displayExtent)
                        .stroke(Color.accentColor.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .allowsHitTesting(false)
                    radialHandles(similarity.influence, extent: extent, displayExtent: displayExtent) { radial in
                        var updated = similarity; updated.influence = radial
                        onChange(.similarity(updated.validated))
                    }
                    Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                        .overlay(Circle().stroke(.black, lineWidth: 1))
                        .position(project(screenPoint(similarity.reference, in: extent), in: extent, to: displayExtent)).allowsHitTesting(false)
                }
            default:
                EmptyView()
            }
        }
        .coordinateSpace(name: coordinateSpace)
        .accessibilityElement(children: .contain)
    }

    private func linearHandles(_ linear: LinearGradientMask, extent: CGRect, displayExtent: CGRect) -> some View {
        let center = screenPoint(linear.center, in: extent)
        let radians = CGFloat(linear.angle) * .pi / 180
        let unit = CGVector(dx: cos(radians), dy: sin(radians))
        let distance = min(extent.width, extent.height) * 0.28
        let direction = CGPoint(x: center.x + unit.dx * distance,
                                y: center.y + unit.dy * distance)
        let transitionHalfWidth = hypot(extent.width, extent.height)
            * CGFloat(0.08 + linear.feather / 100 * 0.42) / 2
        let feather = CGPoint(x: center.x - unit.dx * transitionHalfWidth,
                              y: center.y - unit.dy * transitionHalfWidth)
        return ZStack {
            Path { path in
                path.move(to: project(feather, in: extent, to: displayExtent))
                path.addLine(to: project(direction, in: extent, to: displayExtent))
            }
            .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .allowsHitTesting(false)
            MaskDragHandle(position: project(center, in: extent, to: displayExtent), color: .white,
                           identifier: "mask-handle-center", label: "Gradient center",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = linear
                updated.center = normalized(location, in: extent)
                onChange(.linear(updated.validated))
            } onEnd: { onEnd() }
            MaskDragHandle(position: project(direction, in: extent, to: displayExtent), color: .yellow,
                           identifier: "mask-handle-direction", label: "Gradient angle",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = linear
                let angle = atan2(location.y - center.y, location.x - center.x) * 180 / .pi
                updated.angle = Double(angle)
                onChange(.linear(updated.validated))
            } onEnd: { onEnd() }
            MaskDragHandle(position: project(feather, in: extent, to: displayExtent), color: .orange,
                           identifier: "mask-handle-feather", label: "Gradient feather",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = linear
                let projectedDistance = max(0,
                    -((location.x - center.x) * unit.dx + (location.y - center.y) * unit.dy))
                let diagonal = max(1, hypot(extent.width, extent.height))
                updated.feather = Double(((projectedDistance * 2 / diagonal) - 0.08) / 0.42 * 100)
                onChange(.linear(updated.validated))
            } onEnd: { onEnd() }
        }
    }

    private func radialHandles(_ radial: RadialGradientMask, extent: CGRect, displayExtent: CGRect,
                               change: @escaping (RadialGradientMask) -> Void) -> some View {
        let center = screenPoint(radial.center, in: extent)
        let horizontal = CGPoint(x: min(extent.maxX, center.x + extent.width * radial.radiusX), y: center.y)
        let vertical = CGPoint(x: center.x, y: min(extent.maxY, center.y + extent.height * radial.radiusY))
        let innerScale = CGFloat(1 - radial.feather / 100)
        let feather = CGPoint(x: center.x - extent.width * radial.radiusX * innerScale * 0.707,
                              y: center.y - extent.height * radial.radiusY * innerScale * 0.707)
        let innerRect = CGRect(x: center.x - extent.width * radial.radiusX * innerScale,
                               y: center.y - extent.height * radial.radiusY * innerScale,
                               width: extent.width * radial.radiusX * innerScale * 2,
                               height: extent.height * radial.radiusY * innerScale * 2)
        return ZStack {
            Path { path in
                path.move(to: project(center, in: extent, to: displayExtent)); path.addLine(to: project(horizontal, in: extent, to: displayExtent))
                path.move(to: project(center, in: extent, to: displayExtent)); path.addLine(to: project(vertical, in: extent, to: displayExtent))
                path.move(to: project(center, in: extent, to: displayExtent)); path.addLine(to: project(feather, in: extent, to: displayExtent))
            }
            .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .allowsHitTesting(false)
            ellipse(innerRect, in: extent, to: displayExtent)
                .stroke(.orange.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                .allowsHitTesting(false)
            MaskDragHandle(position: project(center, in: extent, to: displayExtent), color: .white,
                           identifier: "mask-handle-center", label: "Radial center",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = radial
                updated.center = normalized(location, in: extent)
                change(updated.validated)
            } onEnd: { onEnd() }
            MaskDragHandle(position: project(horizontal, in: extent, to: displayExtent), color: .yellow,
                           identifier: "mask-handle-radius-x", label: "Radial width",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = radial
                updated.radiusX = Double(abs(location.x - center.x) / max(1, extent.width))
                change(updated.validated)
            } onEnd: { onEnd() }
            MaskDragHandle(position: project(vertical, in: extent, to: displayExtent), color: .yellow,
                           identifier: "mask-handle-radius-y", label: "Radial height",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = radial
                updated.radiusY = Double(abs(location.y - center.y) / max(1, extent.height))
                change(updated.validated)
            } onEnd: { onEnd() }
            MaskDragHandle(position: project(feather, in: extent, to: displayExtent), color: .orange,
                           identifier: "mask-handle-feather", label: "Radial feather",
                           coordinateSpace: coordinateSpace, onBegin: onBegin) { visibleLocation in
                let location = unproject(visibleLocation, in: extent, from: displayExtent)
                var updated = radial
                let normalizedX = (location.x - center.x) / max(1, extent.width * radial.radiusX)
                let normalizedY = (location.y - center.y) / max(1, extent.height * radial.radiusY)
                let innerRadius = min(1, hypot(normalizedX, normalizedY))
                updated.feather = Double((1 - innerRadius) * 100)
                change(updated.validated)
            } onEnd: { onEnd() }
        }
    }

    private func referenceRect(_ display: CGRect) -> CGRect {
        guard let map, !map.unchanged else { return display }
        return CGRect(origin: display.origin, size: CGSize(
            width: display.width * map.reference.outputSize.width / map.current.outputSize.width,
            height: display.height * map.reference.outputSize.height / map.current.outputSize.height))
    }

    private func project(_ point: CGPoint, in reference: CGRect, to display: CGRect) -> CGPoint {
        guard let map, !map.unchanged else { return point }
        let value = map.display(MaskPoint(x: (point.x - reference.minX) / reference.width,
                                          y: (point.y - reference.minY) / reference.height))
        return screenPoint(value, in: display)
    }

    private func unproject(_ point: CGPoint, in reference: CGRect, from display: CGRect) -> CGPoint {
        guard let map, !map.unchanged else { return point }
        let value = map.stored(MaskPoint(x: (point.x - display.minX) / display.width,
                                         y: (point.y - display.minY) / display.height))
        return screenPoint(value, in: reference)
    }

    private func ellipse(_ rect: CGRect, in reference: CGRect, to display: CGRect) -> Path {
        Path { path in
            for index in 0...64 {
                let angle = CGFloat(index) / 64 * 2 * .pi
                let point = project(CGPoint(x: rect.midX + cos(angle) * rect.width / 2,
                                            y: rect.midY + sin(angle) * rect.height / 2),
                                    in: reference, to: display)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
        }
    }

    private func screenPoint(_ point: MaskPoint, in extent: CGRect) -> CGPoint {
        CGPoint(x: extent.minX + extent.width * point.x,
                y: extent.minY + extent.height * point.y)
    }

    private func normalized(_ point: CGPoint, in extent: CGRect) -> MaskPoint {
        MaskPoint(x: Double((point.x - extent.minX) / max(1, extent.width)),
                  y: Double((point.y - extent.minY) / max(1, extent.height))).validated
    }

    private func fittedRect(_ canvas: CGSize) -> CGRect {
        let imageRatio = imageSize.width / max(1, imageSize.height)
        let canvasRatio = canvas.width / max(1, canvas.height)
        let fitted: CGSize = imageRatio > canvasRatio
            ? CGSize(width: canvas.width, height: canvas.width / imageRatio)
            : CGSize(width: canvas.height * imageRatio, height: canvas.height)
        let base = CGRect(x: (canvas.width - fitted.width) / 2,
                          y: (canvas.height - fitted.height) / 2,
                          width: fitted.width, height: fitted.height)
        return CGRect(x: canvas.width / 2 + (base.minX - canvas.width / 2) * displayScale + displayOffset.width,
                      y: canvas.height / 2 + (base.minY - canvas.height / 2) * displayScale + displayOffset.height,
                      width: base.width * displayScale, height: base.height * displayScale)
    }
}

private struct MaskDragHandle: View {
    let position: CGPoint
    let color: Color
    let identifier: String
    let label: String
    let coordinateSpace: String
    let onBegin: () -> Void
    let onChange: (CGPoint) -> Void
    let onEnd: () -> Void
    @State private var dragging = false

    var body: some View {
        Circle()
            .fill(color)
            .stroke(.black.opacity(0.75), lineWidth: 2)
            .frame(width: 22, height: 22)
            .padding(11)
            .contentShape(Circle())
            .position(position)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace))
                .onChanged { value in
                    if !dragging { dragging = true; onBegin() }
                    onChange(value.location)
                }
                .onEnded { _ in dragging = false; onEnd() })
            .accessibilityElement()
            .accessibilityLabel(Text(LocalizedStringKey(label)))
            .accessibilityIdentifier(identifier)
    }
}

private struct GeometryGrid: View {
    let imageSize: CGSize

    var body: some View {
        return Canvas { context, size in
            let extent = fittedRect(size)
            var path = Path()
            for fraction in [1.0 / 3, 2.0 / 3] {
                path.move(to: CGPoint(x: extent.minX + extent.width * fraction, y: extent.minY))
                path.addLine(to: CGPoint(x: extent.minX + extent.width * fraction, y: extent.maxY))
                path.move(to: CGPoint(x: extent.minX, y: extent.minY + extent.height * fraction))
                path.addLine(to: CGPoint(x: extent.maxX, y: extent.minY + extent.height * fraction))
            }
            context.stroke(path, with: .color(.white.opacity(0.72)), lineWidth: 0.8)
            context.stroke(Path(extent), with: .color(.white.opacity(0.5)), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    private func fittedRect(_ canvas: CGSize) -> CGRect {
        let imageRatio = imageSize.width / max(1, imageSize.height)
        let canvasRatio = canvas.width / max(1, canvas.height)
        let fitted: CGSize = imageRatio > canvasRatio
            ? CGSize(width: canvas.width, height: canvas.width / imageRatio)
            : CGSize(width: canvas.height * imageRatio, height: canvas.height)
        return CGRect(x: (canvas.width - fitted.width) / 2,
                      y: (canvas.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }
}

private struct MaskOverlay: View {
    let mask: LocalMask
    let outlineOnly: Bool
    let maskGeometry: MaskRenderGeometry?
    let imageSize: CGSize
    let displayScale: CGFloat
    let displayOffset: CGSize
    let activeComponentID: UUID?
    let liveBrushStroke: [MaskPoint]
    let liveBrushMode: BrushMode?
    let liveBrushInProgress: Bool
    let onCommittedOverlayReady: () -> Void
    @State private var overlay: CGImage?

    private var activeBrush: BrushMask? {
        guard let component = mask.components.first(where: { $0.id == activeComponentID }),
              case .brush(let brush) = component.shape else { return nil }
        return brush
    }

    private var activeMap: MaskGeometry? {
        guard let component = mask.components.first(where: { $0.id == activeComponentID }) else { return nil }
        return maskGeometry?.mapping(component)
    }

    private var activeOperation: MaskOperation? {
        mask.components.first(where: { $0.id == activeComponentID })?.operation
    }

    /// Keep the expensive Core Image matte at the stroke's starting state. The
    /// in-progress stroke is drawn by SwiftUI and the final matte renders once.
    private var committedMask: LocalMask {
        guard liveBrushInProgress, let liveBrushMode, liveBrushMode != .pan,
              activeComponentID != nil else { return mask }
        var result = mask
        guard let index = result.components.firstIndex(where: { $0.id == activeComponentID }),
              case .brush(var brush) = result.components[index].shape else { return mask }
        if liveBrushMode == .paint {
            if !brush.strokes.isEmpty { brush.strokes.removeLast() }
            if !brush.strokeSizes.isEmpty { brush.strokeSizes.removeLast() }
            if !brush.strokeFeathers.isEmpty { brush.strokeFeathers.removeLast() }
            if !brush.strokeStrengths.isEmpty { brush.strokeStrengths.removeLast() }
        } else {
            if !brush.eraseStrokes.isEmpty { brush.eraseStrokes.removeLast() }
            if !brush.eraseStrokeSizes.isEmpty { brush.eraseStrokeSizes.removeLast() }
            if !brush.eraseStrokeFeathers.isEmpty { brush.eraseStrokeFeathers.removeLast() }
            if !brush.eraseStrokeStrengths.isEmpty { brush.eraseStrokeStrengths.removeLast() }
        }
        result.components[index].shape = .brush(brush)
        return result
    }

    private struct RenderKey: Equatable {
        let mask: LocalMask
        let outlineOnly: Bool
        let imageSize: CGSize
        let geometry: MaskRenderGeometry?
    }

    var body: some View {
        // Keep a concrete view alive before the first bitmap exists; an empty
        // Group does not reliably start its task. Match the photo's canvas frame
        // before applying zoom and pan, including its letterboxed space.
        GeometryReader { geometry in
            if let overlay {
                ZStack {
                    Image(decorative: overlay, scale: 1)
                        .resizable().aspectRatio(contentMode: .fit)
                    if let liveBrushMode, let activeBrush,
                       !liveBrushStroke.isEmpty {
                        liveStrokeCanvas(brush: activeBrush, mode: liveBrushMode,
                                         operation: activeOperation ?? .add,
                                         canvasSize: geometry.size)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .compositingGroup()
                .scaleEffect(displayScale)
                .offset(displayOffset)
            }
        }
        .clipped()
        .task(id: RenderKey(mask: committedMask, outlineOnly: outlineOnly, imageSize: imageSize, geometry: maskGeometry)) {
            let rendered = await MaskOverlayRenderer.shared.render(committedMask, imageSize: imageSize, outlineOnly: outlineOnly, geometry: maskGeometry)
            guard !Task.isCancelled else { return }
            overlay = rendered
            if !liveBrushInProgress, liveBrushMode != nil { onCommittedOverlayReady() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(outlineOnly ? "Mask outline" : "Red mask overlay")
        .accessibilityIdentifier(outlineOnly ? "mask-outline-overlay" : "mask-red-overlay")
    }

    private func liveProjection(canvasSize: CGSize) -> ProjectionTransform {
        guard let map = activeMap, !map.unchanged else { return ProjectionTransform(.identity) }
        func fitted(_ image: CGSize) -> CGRect {
            let scale = min(canvasSize.width / image.width, canvasSize.height / image.height)
            let size = CGSize(width: image.width * scale, height: image.height * scale)
            return CGRect(x: (canvasSize.width - size.width) / 2,
                          y: (canvasSize.height - size.height) / 2, width: size.width, height: size.height)
        }
        let h = map.homography(from: fitted(map.reference.outputSize), to: fitted(imageSize))
        var transform = CATransform3DIdentity
        transform.m11 = h[0]; transform.m21 = h[1]; transform.m41 = h[2]
        transform.m12 = h[3]; transform.m22 = h[4]; transform.m42 = h[5]
        transform.m14 = h[6]; transform.m24 = h[7]; transform.m44 = h[8]
        return ProjectionTransform(transform)
    }

    private func liveStrokeCanvas(brush: BrushMask, mode: BrushMode,
                                  operation: MaskOperation, canvasSize: CGSize) -> some View {
        let removesCoverage = (operation == .add && mode == .erase) ||
            (operation == .subtract && mode == .paint)
        let strength = brush.opacity / 100 * brush.flow / 100
        // Encode strength directly in the pixels participating in the blend.
        // Applying opacity to the Canvas view after `destinationOut` can make
        // SwiftUI flatten the knockout first, so a partial-flow stroke looks
        // fully erased until the committed Core Image matte replaces it.
        let strokeAlpha = outlineOnly ? 0.85 : (removesCoverage ? strength : 0.55 * strength)
        let referenceSize = activeMap?.reference.outputSize ?? imageSize
        let pointMap = activeMap
        return Canvas { context, size in
            guard referenceSize.width > 0, referenceSize.height > 0 else { return }
            let scale = min(size.width / referenceSize.width, size.height / referenceSize.height)
            let fitted = CGSize(width: referenceSize.width * scale, height: referenceSize.height * scale)
            let origin = CGPoint(x: (size.width - fitted.width) / 2,
                                 y: (size.height - fitted.height) / 2)
            let points = liveBrushStroke.map { visible in
                let point = pointMap?.stored(visible) ?? visible
                return CGPoint(x: origin.x + fitted.width * point.x, y: origin.y + fitted.height * point.y)
            }
            guard let first = points.first else { return }
            let storedSize = mode == .paint ? brush.strokeSizes.last : brush.eraseStrokeSizes.last
            let diameter = min(fitted.width, fitted.height) * CGFloat((storedSize ?? brush.size / Double(displayScale)) / 100)
            let linePath: Path? = points.count == 1 ? nil : {
                var line = Path()
                line.move(to: first)
                for point in points.dropFirst() { line.addLine(to: point) }
                return line
            }()
            let baseColor = removesCoverage ? Color.white : Color.red
            if outlineOnly {
                if let linePath {
                    context.stroke(linePath, with: .color(baseColor),
                                   style: StrokeStyle(lineWidth: diameter, lineCap: .round,
                                                      lineJoin: .round))
                } else {
                    context.fill(Path(ellipseIn: CGRect(x: first.x - diameter / 2,
                                                        y: first.y - diameter / 2,
                                                        width: diameter, height: diameter)),
                                 with: .color(baseColor))
                }
                return
            }
            // Reproduce the matte's solid core plus linear feather while the finger
            // moves. Copy makes each narrower layer replace the previous alpha,
            // approximating the maximum composition used by MaskRenderer.
            context.blendMode = .copy
            let innerDiameter = diameter * CGFloat(1 - brush.feather / 100)
            let steps = 16
            for step in 1...steps {
                let progress = CGFloat(step) / CGFloat(steps)
                let width = diameter + (innerDiameter - diameter) * progress
                let color = baseColor.opacity(Double(progress) * strokeAlpha)
                if let linePath {
                    context.stroke(linePath, with: .color(color),
                                   style: StrokeStyle(lineWidth: max(0.5, width), lineCap: .round,
                                                      lineJoin: .round))
                } else {
                    context.fill(Path(ellipseIn: CGRect(x: first.x - width / 2,
                                                        y: first.y - width / 2,
                                                        width: width, height: width)),
                                 with: .color(color))
                }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .projectionEffect(liveProjection(canvasSize: canvasSize))
        // A Canvas blend mode only affects pixels already drawn inside that Canvas.
        // Apply destinationOut to the Canvas view so a subtractive live stroke punches
        // through the sibling red-overlay image in the surrounding compositing group.
        .blendMode(removesCoverage && !outlineOnly ? .destinationOut : .normal)
        .allowsHitTesting(false)
    }
}

private actor MaskOverlayRenderer {
    static let shared = MaskOverlayRenderer()
    private let context = CIContext(options: [.cacheIntermediates: false])

    func render(_ mask: LocalMask, imageSize: CGSize, outlineOnly: Bool, geometry: MaskRenderGeometry?) -> CGImage? {
        guard !Task.isCancelled, imageSize.width > 0, imageSize.height > 0 else { return nil }
        let reduction = min(1, 1_024 / max(imageSize.width, imageSize.height))
        let extent = CGRect(x: 0, y: 0,
                            width: max(1, (imageSize.width * reduction).rounded()),
                            height: max(1, (imageSize.height * reduction).rounded()))
        let image: CIImage
        if outlineOnly {
            // Outline the composed footprint at 5% coverage, independently of layer opacity.
            // This display-only matte includes subtraction and inversion, including brush/Vision masks.
            var footprint = mask
            footprint.opacity = 100
            guard let matte = try? MaskRenderer.makeMask(footprint, extent: extent, geometry: geometry) else { return nil }
            let silhouette = matte.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.05])
            let outer = silhouette.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 1.5])
            let inner = silhouette.applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": 1.5])
            let edge = outer.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: inner])
            image = edge.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0.9, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)
            ]).cropped(to: extent)
        } else {
            guard let red = try? MaskRenderer.makeRedOverlay(mask, extent: extent, geometry: geometry) else { return nil }
            image = red
        }
        guard !Task.isCancelled else { return nil }
        return context.createCGImage(image, from: extent)
    }
}
