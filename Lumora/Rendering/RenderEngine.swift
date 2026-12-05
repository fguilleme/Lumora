import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import os
#endif
#if DEBUG
import Darwin
#endif

private func traceRenderMemory(_ stage: String) {
    #if DEBUG
    guard CommandLine.arguments.contains("--render-memory-probe") else { return }
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    if status == KERN_SUCCESS {
        FileHandle.standardError.write(Data("[Render memory] \(stage): \(info.phys_footprint / 1_048_576) MiB\n".utf8))
    }
    #endif
}

struct RenderResult: Sendable {
    let image: CGImage
    let original: CGImage
    let histogram: Histogram
    let milliseconds: Double
    let cacheHit: Bool
    let gpu: Bool
    let sourceWidth: Int
    let sourceHeight: Int
    let isRAW: Bool
    let optics: OpticsAvailability
}

enum PreviewQuality: Int, Sendable { case interactive = 960, high = 2048 }

/// Spatial effects and model inference retain image-sized GPU buffers in
/// addition to the source. Keep their established budget when compensating a crop.
enum PreviewMemoryBudget {
    static func sourceLimit(for state: EditState) -> Int {
        if let blend = state.presetBlend {
            return min(sourceLimit(for: blend.before.renderingState),
                       sourceLimit(for: blend.target(in: state).renderingState), PreviewQuality.high.rawValue)
        }
        let heavy = !state.beauty.isIdentity || state.depthLens?.enabled == true
            || state.depthLighting?.isActive == true || state.effects.cinematicGlowIntensity > 0
            || !state.creative.effects.isEmpty || !state.repairs.isEmpty || state.masks.count > 3
            || state.detail.blur > 0 || state.masks.contains { $0.adjustments.detail.blur > 0 }
        return heavy ? PreviewQuality.high.rawValue : 4096
    }
}

/// Estimate peak allocations before decoding the source or allocating full-frame GPU textures.
struct ExportMemoryBudget {
    let source: CGSize
    let cropped: CGSize
    let isRAW: Bool
    let state: EditState

    func workingScale(requestedLongEdge: Int, availableBytes: Int) throws -> Double {
        let longEdge = max(cropped.width, cropped.height)
        let sourceBytes = source.width * source.height * (isRAW ? 20 : 8)
        let bytesPerPixel = Self.workingBytesPerPixel(for: state)
        let nativeBytes = sourceBytes + cropped.width * cropped.height * bytesPerPixel
        // Leave room for inference, encoding and changes in iOS's process limit.
        let budget = Double(availableBytes) * 0.65
        if nativeBytes <= budget { return 1 }

        let scale = min(1, Double(requestedLongEdge) / longEdge)
        if scale < 1, nativeBytes * scale * scale <= budget { return scale }

        let suggested = [2048, 1024].first { maximum in
            guard maximum < requestedLongEdge else { return false }
            let ratio = Double(maximum) / longEdge
            return nativeBytes * ratio * ratio <= budget
        }
        throw ExportError.insufficientMemory(suggestedMaximum: suggested)
    }

    private static func workingBytesPerPixel(for state: EditState) -> Double {
        if let blend = state.presetBlend {
            // Either endpoint can carry the expensive effects, even if the preset removes them.
            return max(workingBytesPerPixel(for: blend.before.renderingState),
                       workingBytesPerPixel(for: blend.target(in: state).renderingState))
                + 24 * Double(state.presetRenderCount)
        }
        var bytesPerPixel = 16.0
        if PreviewMemoryBudget.sourceLimit(for: state) == PreviewQuality.high.rawValue { bytesPerPixel += 24 }
        if state.depthLens?.enabled == true { bytesPerPixel += 48 }
        if state.depthLighting?.isActive == true { bytesPerPixel += 12 }
        if state.effects.cinematicGlowIntensity > 0 { bytesPerPixel += 60 }
        if !state.repairs.isEmpty { bytesPerPixel += 16 }
        return bytesPerPixel
    }
}

/// Serial GPU owner. No UI state and no full-resolution decode on slider events.
actor RenderEngine {
    private struct PreviewCacheKey: Hashable { let maximum: Int; let profileCorrection: Bool }
    private let context: CIContext
    private var cinematicGlowGPU: CinematicGlowGPU?
    private var depthLensEngine: DepthLensEngine?
    private var depthLensGeometry: GeometrySettings?
    private var depthLensOptics: OpticsSettings?
    private let gpu: Bool
    private var sourceURL: URL?
    private var sources: [PreviewCacheKey: CGImage] = [:]
    private var sourceWidth = 0
    private var sourceHeight = 0
    private var raw = false
    private var opticsAvailability = OpticsAvailability()
    private var colorLUTs: [(EditState, Data)] = []
    private(set) var colorLUTBuildCount = 0
    private var autoCache: (AutoAnalysisKey, AutoProposal)?
    private var coreAutoCache: (CoreAutoCacheKey, CoreImageAutoEngine.Capture)?
    private var mixerCoverageCache: (MixerCoverageSource, CGImage, [Float]?)?
    private var autoBaselines: [(AutoBaselineKey, CGImage)] = []
    private struct PresetEndpointKey: Equatable {
        let state: EditState
        let extent: CGRect
        let bypassCreative: Bool
        let decodedProfileCorrection: Bool
        let region: CGRect?
    }
    private var presetEndpoints: [(PresetEndpointKey, CGImage, CGRect)] = []
    private var beautyCache: (BeautyAnalysisKey, BeautyMasks)?
    private(set) var autoBaselineBuildCount = 0

    private struct CoreAutoCacheKey: Equatable {
        var url: URL
        var sourceVersion: String
        var optics: OpticsSettings
        var geometry: GeometrySettings
        var repairs: [ImageRepair]
    }
    private struct AutoBaselineKey: Equatable {
        var maximum: Int
        var optics: OpticsSettings
        var geometry: GeometrySettings
        var recipe: CoreImageAutoState
    }
    private struct BeautyAnalysisKey: Equatable {
        var url: URL?
        var width: Int
        var height: Int
        var optics: OpticsSettings
        var geometry: GeometrySettings
    }

    init() {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB) as Any,
            .cacheIntermediates: false
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: options)
            gpu = true
        } else {
            context = CIContext(options: options.merging([.useSoftwareRenderer: true]) { _, new in new })
            gpu = false
        }
    }

    func lightingNormalInferenceCount() -> Int { depthLensEngine?.normalInferenceCount ?? 0 }
    func depthLensInferenceCount() -> Int { depthLensEngine?.inferenceCount ?? 0 }

    func clearCaches() {
        mixerCoverageCache = nil
        cinematicGlowGPU?.releaseFrame()
        depthLensEngine?.invalidate()
        depthLensGeometry = nil; depthLensOptics = nil
        sources.removeAll()
        autoCache = nil
        coreAutoCache = nil
        autoBaselines.removeAll()
        presetEndpoints.removeAll()
        beautyCache = nil
        colorLUTs.removeAll()
        opticsAvailability = OpticsAvailability()
        context.clearCaches()
    }

    func render(url: URL, state savedState: EditState, quality: PreviewQuality, bypassCreative: Bool = false) throws -> RenderResult {
        let state = savedState.renderingState
        traceRenderMemory("start")
        try Task.checkCancellation()
        let start = ContinuousClock.now
        if sourceURL != url {
            clearCaches()
            sourceURL = url
        }
        let maximum = quality == .interactive && (state.depthLens?.enabled == true || state.depthLighting?.isActive == true) ? 640 : quality.rawValue
        let key = PreviewCacheKey(maximum: maximum, profileCorrection: state.optics.profileCorrection)
        let hit = sources[key] != nil
        let original = try preview(url: url, maximum: maximum, optics: state.optics)
        try Task.checkCancellation()
        let nativeLong = max(sourceWidth, sourceHeight), nativeShort = min(sourceWidth, sourceHeight)
        let orientedSize = original.width >= original.height
            ? CGSize(width: nativeLong, height: nativeShort) : CGSize(width: nativeShort, height: nativeLong)
        let sourceLimit = PreviewMemoryBudget.sourceLimit(for: state)
        if sources.keys.contains(where: { $0.maximum > sourceLimit }) {
            sources = sources.filter { $0.key.maximum <= sourceLimit }
            context.clearCaches()
        }
        let processingMaximum = quality == .high
            ? GeometryRenderer.previewSourceMaximum(sourceSize: orientedSize, settings: state.geometry,
                                                    outputMaximum: maximum, sourceLimit: sourceLimit)
            : maximum
        let working = processingMaximum == maximum ? original
            : try preview(url: url, maximum: processingMaximum, optics: state.optics)
        let input = CIImage(cgImage: working)
        traceRenderMemory("decoded \(working.width)x\(working.height)")
        let baseline = state.presetBlend == nil
            ? try previewAutoBaseline(input, state: state, maximum: processingMaximum) : nil
        let image = try adjusted(input, state: state, bypassCreative: bypassCreative, autoBaseline: baseline,
                                 cachePresetEndpoints: true)
        traceRenderMemory("graph prepared")
        // The source may be larger for a tight crop; bound the displayed result.
        let displayScale = min(1, CGFloat(maximum) / max(image.extent.width, image.extent.height))
        let displayed: CIImage
        if displayScale < 1 {
            let resize = CIFilter.lanczosScaleTransform()
            resize.inputImage = image; resize.scale = Float(displayScale); resize.aspectRatio = 1
            guard let output = resize.outputImage else { throw PhotoError.renderFailed }
            displayed = output
        } else { displayed = image }
        try Task.checkCancellation()
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let result = context.createCGImage(displayed, from: displayed.extent, format: .RGBA8, colorSpace: space)
        else { throw PhotoError.renderFailed }
        traceRenderMemory("rendered")
        try Task.checkCancellation()
        let histogram = Histogram.compute(result)
        let duration = start.duration(to: .now)
        let milliseconds = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return RenderResult(image: result, original: original, histogram: histogram, milliseconds: milliseconds,
                            cacheHit: hit, gpu: gpu, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                            isRAW: raw, optics: opticsAvailability)
    }

    /// Common pre-development input, viewed through the current crop. No Creative FX.
    func autoAnalysis(url: URL, state savedState: EditState, maskID: UUID? = nil, maximum: Int = 512) throws -> AutoAnalysisResult {
        let state = savedState.renderingState
        let start = ContinuousClock.now
        let metadata = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let version = "\(metadata.contentModificationDate?.timeIntervalSince1970 ?? 0)-\(metadata.fileSize ?? 0)"
        let key = AutoAnalysisKey(url: url, version: version, state: state, maskID: maskID, maximum: maximum)
        if let cached = autoCache, cached.0 == key {
            return .init(proposal: cached.1, cacheHit: true, milliseconds: autoMilliseconds(start))
        }
        try Task.checkCancellation()
        let input: CIImage
        if let raw = RAWDecoder.filter(url) {
            raw.isLensCorrectionEnabled = state.optics.profileCorrection && raw.isLensCorrectionSupported
            raw.scaleFactor = Float(min(1, Double(maximum * 2) / max(raw.nativeSize.width, raw.nativeSize.height)))
            guard let decoded = raw.outputImage else { throw PhotoError.unreadable }
            input = decoded
        } else {
            guard let decoded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw PhotoError.unreadable }
            input = decoded
        }
        let prepared: CIImage
        if key.mask != nil { prepared = try adjusted(input, state: key.upstream, bypassCreative: true) }
        else {
            let repaired = try ImageRepairRenderer.apply(input, repairs: state.repairs)
            prepared = GeometryRenderer.apply(try OpticsRenderer.apply(repaired, settings: state.optics), settings: state.geometry)
        }
        let maskGeometry = MaskRenderGeometry(sourceSize: input.extent.size, current: state.geometry)
        let matte = try key.mask.map { try MaskRenderer.makeMask($0, extent: prepared.extent, geometry: maskGeometry) }
        let pixels = AutoAnalysisInput.pixels(prepared, context: context, maximum: maximum, mask: matte)
        try Task.checkCancellation()
        let proposal = AutoProposal(ImageAnalysis.measure(pixels))
        try Task.checkCancellation()
        autoCache = (key, proposal)
        return .init(proposal: proposal, cacheHit: false, milliseconds: autoMilliseconds(start))
    }

    private func autoMilliseconds(_ start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// Materialize at most two extended-linear half-float preview baselines.
    /// Manual sliders reuse these pixels; export still evaluates the saved recipe
    /// at full resolution rather than upscaling a preview.
    private func previewAutoBaseline(_ input: CIImage, state: EditState, maximum: Int) throws -> CIImage? {
        guard state.repairs.isEmpty else { return nil }
        guard let recipe = state.coreImageAuto else { return nil }
        // A healed image cannot reuse the unhealed Auto baseline. Neutral/disabled
        // corrections keep the existing cache path and its exact pixel identity.
        guard state.beauty.amount == 0 || !state.beauty.corrections.contains(where: { $0.enabled && $0.strength > 0 }) else { return nil }
        let key = AutoBaselineKey(maximum: maximum, optics: state.optics,
                                  geometry: state.geometry, recipe: recipe)
        if let cached = autoBaselines.first(where: { $0.0 == key }) {
            return CIImage(cgImage: cached.1)
        }
        var image = try OpticsRenderer.apply(input, settings: state.optics)
        image = GeometryRenderer.apply(image, settings: state.geometry)
        image = try CoreImageAutoEngine.apply(recipe, to: image)
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let bitmap = context.createCGImage(image, from: image.extent, format: .RGBAh,
                                                 colorSpace: space) else { throw PhotoError.renderFailed }
        autoBaselineBuildCount &+= 1
        autoBaselines.removeAll { $0.0.maximum == maximum }
        autoBaselines.append((key, bitmap))
        if autoBaselines.count > 2 { autoBaselines.removeFirst() }
        return CIImage(cgImage: bitmap)
    }

    /// Auto sees the oriented source after lens/crop geometry, before any manual
    /// development setting. Only this explicit user action runs Apple's analysis.
    func captureCoreImageAuto(url: URL, state savedState: EditState) throws -> (CoreImageAutoEngine.Capture, Bool, Double) {
        let state = savedState.renderingState
        let start = ContinuousClock.now
        if sourceURL != url {
            clearCaches()
            sourceURL = url
        }
        let metadata = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let key = CoreAutoCacheKey(url: url,
            sourceVersion: "\(metadata.contentModificationDate?.timeIntervalSince1970 ?? 0)-\(metadata.fileSize ?? 0)",
            optics: state.optics, geometry: state.geometry, repairs: state.repairs)
        if let cached = coreAutoCache, cached.0 == key {
            return (cached.1, true, autoMilliseconds(start))
        }
        try Task.checkCancellation()
        let source: CIImage
        if let rawFilter = RAWDecoder.filter(url) {
            rawFilter.isLensCorrectionEnabled = state.optics.profileCorrection && rawFilter.isLensCorrectionSupported
            rawFilter.scaleFactor = Float(min(1, 2048 / max(rawFilter.nativeSize.width, rawFilter.nativeSize.height)))
            guard let decoded = rawFilter.outputImage else { throw PhotoError.unreadable }
            source = decoded
        } else {
            guard let decoded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw PhotoError.unreadable }
            source = decoded
        }
        let normalized = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
        let repaired = try ImageRepairRenderer.apply(normalized, repairs: state.repairs)
        let prepared = GeometryRenderer.apply(try OpticsRenderer.apply(repaired, settings: state.optics), settings: state.geometry)
        let scale = min(1, 2048 / max(prepared.extent.width, prepared.extent.height))
        let sample = scale < 1 ? prepared.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : prepared
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let bitmap = context.createCGImage(sample, from: sample.extent.integral, format: .RGBAh, colorSpace: space)
        else { throw PhotoError.renderFailed }
        try Task.checkCancellation()
        let captured = try CoreImageAutoEngine.capture(CIImage(cgImage: bitmap))
        coreAutoCache = (key, captured)
        return (captured, false, autoMilliseconds(start))
    }

    /// Diagnostics evaluate the unchanged production graph, not a second Auto renderer.
    func autoDiagnosticDevelopment(_ input: CIImage, state: EditState) throws -> CIImage {
        try applyDevelopment(input, state: state.renderingState)
    }

    /// A single Vision pass is shared by the Beauty panel and subsequent
    /// interactive/HQ renders. The analysis key excludes slider values.
    func beautyAnalysis(url: URL, state savedState: EditState) throws -> BeautyMasks {
        let state = savedState.renderingState
        if sourceURL != url { clearCaches(); sourceURL = url }
        let original = try preview(url: url, maximum: 1_024, optics: state.optics)
        return try beautyMasks(for: CIImage(cgImage: original), state: state)
    }

    func prepareManualHealing(url: URL, state savedState: EditState) throws -> ManualHealingAnalysis {
        let state = savedState.renderingState
        if sourceURL != url { clearCaches(); sourceURL = url }
        let original = try preview(url: url, maximum: 1_024, optics: state.optics)
        let source = CIImage(cgImage: original)
        var canonical = state; canonical.geometry = GeometrySettings()
        let masks = try beautyMasks(for: source, state: canonical)
        let optical = try OpticsRenderer.apply(source, settings: state.optics)
        // Auto is geometry-dependent; healing remains in canonical coordinates before Auto.
        let developed = state.coreImageAuto == nil ? try applyDevelopment(optical, state: state, deferDetail: true) : optical
        return try ManualHealingAnalysis.prepare(developed, masks: masks, context: context)
    }

    func prepareImageRepair(url: URL, state: EditState) throws -> ManualHealingAnalysis {
        if sourceURL != url { clearCaches(); sourceURL = url }
        let original = try preview(url: url, maximum: 1024, optics: state.renderingState.optics)
        return try ManualHealingAnalysis.prepare(CIImage(cgImage: original), masks: nil, context: context)
    }

    func prepareEraserObjectImage(url: URL, state: EditState) throws -> CGImage {
        if sourceURL != url { clearCaches(); sourceURL = url }
        let original = try preview(url: url, maximum: 1024, optics: state.renderingState.optics)
        guard !state.repairs.isEmpty else { return original }
        let input = try ImageRepairRenderer.apply(CIImage(cgImage: original), repairs: state.repairs)
        guard let bitmap = context.createCGImage(input, from: input.extent, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        else { throw PhotoError.renderFailed }
        return bitmap
    }

    func generateRepair(url: URL, state: EditState, correction: ManualBlemishCorrection,
                        diagnostics: InpaintingDiagnostics? = nil) throws -> ImageRepair {
        if sourceURL != url { clearCaches(); sourceURL = url }
        // Inpainting and depth inference must not retain their model workspaces together.
        depthLensEngine = nil
        depthLensGeometry = nil; depthLensOptics = nil
        cinematicGlowGPU = nil
        context.clearCaches()
        defer { context.clearCaches() }
        let decode = ContinuousClock.now
        let original = try preview(url: url, maximum: 2048, optics: state.renderingState.optics)
        try Task.checkCancellation()
        var sourceState = state
        sourceState.repairs.removeAll { $0.id == correction.id }
        let originalInput = CIImage(cgImage: original)
        let input = try ImageRepairRenderer.apply(originalInput, repairs: sourceState.repairs)
        diagnostics?.phase("sourcePreparation", since: decode)
        diagnostics?.measure("sourceImageWidth", Double(sourceWidth))
        diagnostics?.measure("sourceImageHeight", Double(sourceHeight))
        diagnostics?.measure("decodedImageWidth", Double(original.width))
        diagnostics?.measure("decodedImageHeight", Double(original.height))
        diagnostics?.image("00-original", originalInput, context: context)
        if !sourceState.repairs.isEmpty { diagnostics?.image("01-source-with-prior-repairs", input, context: context) }
        return try InpaintingRenderer.generate(input, correction: correction, context: context, diagnostics: diagnostics)
    }

    private func beautyMasks(for source: CIImage, state: EditState) throws -> BeautyMasks {
        let key = BeautyAnalysisKey(url: sourceURL,
            width: sourceURL == nil ? Int(source.extent.width) : sourceWidth,
            height: sourceURL == nil ? Int(source.extent.height) : sourceHeight,
            optics: state.optics, geometry: state.geometry)
        if let beautyCache, beautyCache.0 == key { return beautyCache.1 }
        try Task.checkCancellation()
        var prepared = try OpticsRenderer.apply(source, settings: state.optics)
        prepared = GeometryRenderer.apply(prepared, settings: state.geometry)
        let scale = min(1, 1_024 / max(prepared.extent.width, prepared.extent.height))
        if scale < 1 { prepared = prepared.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = context.createCGImage(prepared, from: prepared.extent.integral,
                                                 format: .RGBA8, colorSpace: color)
        else { throw PhotoError.renderFailed }
        let masks = try BeautyFaceAnalysis.analyze(bitmap)
        try Task.checkCancellation()
        beautyCache = (key, masks)
        return masks
    }

    /// Shared adjustment graph for both preview and export. No SwiftUI or bitmap history.
    private func adjusted(_ original: CIImage, state: EditState, bypassCreative: Bool = false,
                          autoBaseline: CIImage? = nil, cachePresetEndpoints: Bool = false,
                          decodedProfileCorrection: Bool? = nil, presetRegion: CGRect? = nil) throws -> CIImage {
        if let blend = state.presetBlend {
            let decodedProfile = decodedProfileCorrection ?? state.optics.profileCorrection
            let after = blend.target(in: state).renderingState
            var before = blend.before.renderingState
            // A single output frame requires a single crop/rotation at intermediate amounts.
            // Endpoints at exactly 0/100 are unwrapped by renderingState before this graph.
            before.geometry = after.geometry
            let first = try presetEndpoint(original, state: before, bypassCreative: bypassCreative,
                cache: cachePresetEndpoints, decodedProfileCorrection: decodedProfile, region: presetRegion)
            try Task.checkCancellation()
            let last = try presetEndpoint(original, state: after, bypassCreative: bypassCreative,
                cache: cachePresetEndpoints, decodedProfileCorrection: decodedProfile, region: presetRegion)
            return try PresetIntensity.mix(first, last, percent: blend.percent)
        }
        let input = try ImageRepairRenderer.apply(original, repairs: state.repairs)
        let maskGeometry = MaskRenderGeometry(sourceSize: input.extent.size, current: state.geometry)
        var image: CIImage
        let beautyActive = !state.beauty.isIdentity
        if let autoBaseline {
            image = autoBaseline
            image = try applyDevelopment(image, state: state, deferDetail: beautyActive)
        } else if let auto = state.coreImageAuto {
            image = try OpticsRenderer.apply(input, settings: state.optics)
            image = try ManualHealingRenderer.apply(image, corrections: state.beauty.corrections, amount: state.beauty.amount)
            image = GeometryRenderer.apply(image, settings: state.geometry)
            image = try CoreImageAutoEngine.apply(auto, to: image)
            image = try applyDevelopment(image, state: state, deferDetail: beautyActive)
        } else {
            // Preserve the rendering order of every existing document.
            image = try OpticsRenderer.apply(input, settings: state.optics)
            image = try applyDevelopment(image, state: state, deferDetail: beautyActive)
            image = try ManualHealingRenderer.apply(image, corrections: state.beauty.corrections, amount: state.beauty.amount)
            image = GeometryRenderer.apply(image, settings: state.geometry)
        }
        if beautyActive {
            traceRenderMemory("before beauty")
            var frozenV1 = state.beauty
            frozenV1.finishing = nil
            frozenV1.corrections = []
            if !frozenV1.isIdentity || !(state.beauty.finishing?.isIdentity ?? true) {
                let masks = try beautyMasks(for: input, state: state)
                image = try BeautyRenderer.apply(image, settings: frozenV1, masks: masks)
                image = try BeautyV2Renderer.apply(image, settings: state.beauty.finishing ?? .init(),
                                                    masks: masks, amount: state.beauty.amount)
            }
            image = try DetailRenderer.apply(image, settings: state.detail)
            var finishing = state.effects; finishing.grain = 0
            image = try EffectsRenderer.applyFinishing(image, settings: finishing)
            traceRenderMemory("after beauty")
        }
        for layer in state.masks.prefix(16).map(\.validated)
            where layer.isVisible && layer.opacity > 0 && !layer.adjustments.isIdentity {
            let matte = try MaskRenderer.makeMask(layer, extent: image.extent, geometry: maskGeometry)
            let developed = try applyDevelopment(image, state: layer.adjustments.editState)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = developed
            blend.backgroundImage = image
            blend.maskImage = matte
            guard let output = blend.outputImage else { throw PhotoError.renderFailed }
            image = output.cropped(to: image.extent)
        }
        if state.depthLens?.enabled == true || state.depthLighting?.isActive == true {
            traceRenderMemory("before depth models")
            if depthLensEngine == nil { depthLensEngine = try DepthLensEngine() }
            if depthLensGeometry != state.geometry || depthLensOptics != state.optics {
                depthLensEngine?.invalidate()
                depthLensGeometry = state.geometry; depthLensOptics = state.optics
            }
            if !depthLensEngine!.hasDepth {
                // Identical analysis decode in preview, HQ, and native export.
                let source: CIImage
                if let sourceURL { source = CIImage(cgImage: try preview(url: sourceURL, maximum: 1024, optics: state.optics)) }
                else { source = input }
                let optical = try OpticsRenderer.apply(source, settings: state.optics)
                try depthLensEngine!.estimate(GeometryRenderer.apply(optical, settings: state.geometry))
                traceRenderMemory("depth estimated")
            }
            if let lighting = state.depthLighting, lighting.isActive {
                if lighting.surfaceNormals {
                    let source: CIImage
                    if let sourceURL { source = CIImage(cgImage: try preview(url: sourceURL, maximum:1024, optics:state.optics)) }
                    else { source = input }
                    let optical = try OpticsRenderer.apply(source, settings: state.optics)
                    try depthLensEngine!.prepareNormals(GeometryRenderer.apply(optical, settings:state.geometry))
                    traceRenderMemory("normals estimated")
                }
                let materials: DepthLightingMaterials?
                if lighting.portraitShading > 0 {
                    materials = DepthLightingMaterials(masks: try beautyMasks(for:input,state:state))
                } else { materials = nil }
                image = try depthLensEngine!.applyLighting(image, settings: lighting, materials:materials)
            }
            if let settings = state.depthLens, settings.enabled {
                image = try depthLensEngine!.apply(image, settings: settings)
            } else { depthLensEngine?.releaseFrame() }
        } else { depthLensEngine?.releaseFrame() }
        if state.effects.cinematicGlowIntensity > 0 {
            if cinematicGlowGPU == nil { cinematicGlowGPU = try CinematicGlowGPU() }
            image = try cinematicGlowGPU!.apply(image, intensity: state.effects.cinematicGlowIntensity)
        }
        // Legacy grain is retained on disk but now uses the shared engine, after geometry/detail.
        var grain = state.effects.grainSettings
        image = try FilmGrainEngine.apply(image, settings: grain)
        for layer in state.masks where layer.isVisible && layer.opacity > 0 && layer.adjustments.effects.grain > 0 {
            grain = layer.adjustments.effects.grainSettings
            let output = try FilmGrainEngine.apply(image, settings: grain)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = output; blend.backgroundImage = image
            blend.maskImage = try MaskRenderer.makeMask(layer, extent: image.extent, geometry: maskGeometry)
            guard let mixed = blend.outputImage else { throw PhotoError.renderFailed }
            image = mixed.cropped(to: image.extent)
        }
        if !bypassCreative {
            image = try CreativeStackRenderer.apply(image, stack: state.creative, masks: state.masks, geometry: maskGeometry)
        }
        return image
    }

    /// Freeze each complete endpoint before rendering the other: spatial GPU effects
    /// reuse their textures, which must never mutate the already rendered baseline.
    private func presetEndpoint(_ original: CIImage, state: EditState, bypassCreative: Bool,
                                cache: Bool, decodedProfileCorrection: Bool, region: CGRect?) throws -> CIImage {
        let key = PresetEndpointKey(state: state, extent: original.extent, bypassCreative: bypassCreative,
                                    decodedProfileCorrection: decodedProfileCorrection, region: region)
        if cache, let hit = presetEndpoints.first(where: { $0.0 == key }) {
            return CIImage(cgImage: hit.1)
                .transformed(by: CGAffineTransform(translationX: hit.2.minX, y: hit.2.minY))
        }
        var input = original
        if state.optics.profileCorrection != decodedProfileCorrection,
           let sourceURL, let rawFilter = RAWDecoder.filter(sourceURL) {
            rawFilter.isLensCorrectionEnabled = state.optics.profileCorrection && rawFilter.isLensCorrectionSupported
            let native = rawFilter.nativeSize
            rawFilter.scaleFactor = Float(min(1, max(original.extent.width, original.extent.height)
                / max(native.width, native.height)))
            guard let output = rawFilter.outputImage else { throw PhotoError.unreadable }
            input = output.transformed(by: CGAffineTransform(translationX: -output.extent.minX, y: -output.extent.minY))
        }
        let baseline = cache && state.presetBlend == nil
            ? try previewAutoBaseline(input, state: state, maximum: Int(max(input.extent.width, input.extent.height))) : nil
        var rendered = try adjusted(input, state: state, bypassCreative: bypassCreative, autoBaseline: baseline,
            cachePresetEndpoints: cache, decodedProfileCorrection: state.optics.profileCorrection, presetRegion: region)
        if let region { rendered = rendered.cropped(to: region) }
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let bitmap = context.createCGImage(rendered, from: rendered.extent, format: .RGBAh,
                                                  colorSpace: space, deferred: false)
        else { throw PhotoError.renderFailed }
        if cache {
            presetEndpoints.removeAll { $0.0 == key }
            presetEndpoints.append((key, bitmap, rendered.extent))
            if presetEndpoints.count > 2 { presetEndpoints.removeFirst(presetEndpoints.count - 2) }
        }
        return CIImage(cgImage: bitmap)
            .transformed(by: CGAffineTransform(translationX: rendered.extent.minX, y: rendered.extent.minY))
    }

    /// Applies the photographic controls carried by either the full-frame base layer
    /// or a masked adjustment layer. Spatial document transforms stay outside this graph.
    private func applyDevelopment(_ input: CIImage, state: EditState,
                                  deferDetail: Bool = false) throws -> CIImage {
        try DevelopmentRenderer.apply(input, state: state, deferDetail: deferDetail) { colorState in
            if let index = colorLUTs.firstIndex(where: { $0.0 == colorState }) {
                let hit = colorLUTs.remove(at: index)
                colorLUTs.append(hit)
                return hit.1
            }
            let data = try Self.makeCube(colorState)
            colorLUTBuildCount += 1
            colorLUTs.append((colorState, data))
            // Cover the base plus all 16 supported masks and recent values.
            // 24 tables of 32³ RGBA floats retain at most 12 MiB.
            if colorLUTs.count > 24 { colorLUTs.removeFirst() }
            return data
        }
    }

    /// A preview aid only; this bitmap never enters the photographic graph or export.
    func mixerCoverage(_ request: MixerCoverageRequest) throws -> CGImage {
        if sourceURL != request.source.url { clearCaches(); sourceURL = request.source.url }
        if mixerCoverageCache?.0 != request.source {
            let source = request.source
            let original = try preview(url: source.url, maximum: 1536, optics: source.state.optics)
            let input = CIImage(cgImage: original)
            var image = try adjusted(input, state: source.state, bypassCreative: true)
            if let local = source.local { image = try applyDevelopment(image, state: local, deferDetail: true) }
            let extent = image.extent
            let scale = min(1, 768 / max(extent.width, extent.height))
            let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            image = image.transformed(by: transform)
            let bounds = CGRect(x: 0, y: 0, width: max(1, floor(image.extent.width)), height: max(1, floor(image.extent.height)))
            guard let bitmap = context.createCGImage(image, from: bounds, format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { throw PhotoError.renderFailed }
            var matte: [Float]?
            if let mask = source.mask {
                let map = MaskRenderGeometry(sourceSize: input.extent.size, current: source.state.geometry)
                let maskImage = try MaskRenderer.makeMask(mask, extent: extent, geometry: map).transformed(by: transform)
                var rgba = [Float](repeating: 0, count: bitmap.width * bitmap.height * 4)
                context.render(maskImage, toBitmap: &rgba, rowBytes: bitmap.width * 16, bounds: bounds,
                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
                matte = stride(from: 0, to: rgba.count, by: 4).map { rgba[$0] }
            }
            try Task.checkCancellation()
            mixerCoverageCache = (source, bitmap, matte)
        }
        guard let cached = mixerCoverageCache,
              let output = try ColorMixerCoverage.make(from: cached.1, matte: cached.2, channel: request.channel)
        else { throw PhotoError.renderFailed }
        return output
    }

    func export(request: ExportRequest, settings: ExportSettings, directory: URL,
                availableMemoryLimit: Int? = nil,
                progress: @Sendable (ExportStage) -> Void = { _ in }) throws -> ExportedPhoto {
        traceRenderMemory("export start")
        try Task.checkCancellation()
        if sourceURL != request.sourceURL { clearCaches(); sourceURL = request.sourceURL }
        cinematicGlowGPU?.releaseFrame()
        depthLensEngine?.releaseFrame()
        presetEndpoints.removeAll()
        context.clearCaches()
        defer { context.clearCaches(); cinematicGlowGPU?.releaseFrame(); depthLensEngine?.releaseFrame() }
        let settings = settings.validated
        let state = request.state.validated.renderingState
        guard ExportFormat.available.contains(settings.format) else { throw ExportError.unsupportedFormat }
        progress(.decoding)
        let source = CGImageSourceCreateWithURL(request.sourceURL as CFURL, nil)
        let metadata = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
        let raw = RAWDecoder.filter(request.sourceURL)
        let native: CIImage
        if let raw {
            raw.isLensCorrectionEnabled = state.optics.profileCorrection && raw.isLensCorrectionSupported
            // Resize only after geometry. Downsampling the RAW before a crop
            // discarded source detail and undershot the requested export size.
            guard let output = raw.outputImage else { throw PhotoError.unreadable }
            native = output
        } else {
            guard let decoded = CIImage(contentsOf: request.sourceURL, options: [.applyOrientationProperty: true]) else { throw PhotoError.unreadable }
            native = decoded
        }
        let crop = GeometryRenderer.apply(native, settings: state.geometry).extent.size
        guard crop.width.isFinite, crop.height.isFinite, crop.width >= 1, crop.height >= 1 else {
            throw PhotoError.renderFailed
        }
        let outputSize = settings.dimensions(width: Int(crop.width), height: Int(crop.height))
        var availableBytes = availableMemoryLimit
        #if os(iOS) && !targetEnvironment(simulator)
        availableBytes = min(availableBytes ?? Int.max, os_proc_available_memory())
        #endif
        let workingScale: Double
        if let availableBytes {
            traceRenderMemory("export crop \(crop), available \(availableBytes / 1_048_576) MiB")
            workingScale = try ExportMemoryBudget(source: native.extent.size, cropped: crop, isRAW: raw != nil, state: state)
                .workingScale(requestedLongEdge: max(outputSize.width, outputSize.height), availableBytes: availableBytes)
        } else { workingScale = 1 }
        let input: CIImage
        if workingScale == 1 {
            input = native
        } else if let raw {
            raw.scaleFactor = Float(workingScale)
            guard let output = raw.outputImage else { throw PhotoError.unreadable }
            input = output
        } else {
            let maximum = Int(ceil(max(native.extent.width, native.extent.height) * workingScale))
            guard let source,
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximum,
                    kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary) else { throw PhotoError.unreadable }
            input = CIImage(cgImage: thumbnail)
        }
        traceRenderMemory("export source \(input.extent.size)")
        try Task.checkCancellation()
        var image = input.transformed(by: CGAffineTransform(translationX: -input.extent.minX, y: -input.extent.minY))
        progress(.rendering)
        image = try adjusted(image, state: state)
        traceRenderMemory("export graph")
        let dimensions = workingScale < 1 ? outputSize
            : settings.dimensions(width: Int(image.extent.width), height: Int(image.extent.height))
        if dimensions.width != Int(image.extent.width) || dimensions.height != Int(image.extent.height) {
            let scale = CIFilter.lanczosScaleTransform()
            scale.inputImage = image
            scale.scale = Float(Double(dimensions.height) / image.extent.height)
            scale.aspectRatio = Float((Double(dimensions.width) / image.extent.width) / (Double(dimensions.height) / image.extent.height))
            guard let output = scale.outputImage else { throw PhotoError.renderFailed }
            image = output.cropped(to: CGRect(x: 0, y: 0, width: dimensions.width, height: dimensions.height))
        }
        let bounds = CGRect(x: 0, y: 0, width: dimensions.width, height: dimensions.height)
        // JPEG cannot carry alpha. Composite on white explicitly rather than encoding undefined transparent pixels.
        if settings.format == .jpeg {
            image = image.composited(over: CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: bounds))
        }
        try Task.checkCancellation()
        guard let space = settings.colorSpace.cgColorSpace,
              let bitmap = context.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: space)
        else { throw PhotoError.renderFailed }
        traceRenderMemory("export bitmap")
        try Task.checkCancellation()
        progress(.encoding)
        // Unique output directory and staging file: never overwrite the original or expose a partial export.
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appendingPathComponent("render.partial")
        let output = folder.appendingPathComponent("Lumora." + settings.format.filenameExtension)
        do {
            guard let destination = CGImageDestinationCreateWithURL(staging as CFURL, settings.format.type.identifier as CFString, 1, nil) else {
                throw ExportError.encodingFailed
            }
            let properties = ExportMetadata.properties(source: metadata, settings: settings, width: dimensions.width, height: dimensions.height)
            CGImageDestinationAddImage(destination, bitmap, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw ExportError.encodingFailed }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: staging, to: output)
            let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            try Task.checkCancellation()
            progress(.finished)
            return ExportedPhoto(url: output, width: dimensions.width, height: dimensions.height, byteCount: size)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Region is normalized in post-geometry coordinates, origin lower-left.
    /// Builds a lazy full-resolution graph and materializes only a bounded output rectangle.
    /// Decoder internals may still decode the full original (notably RAW).
    func renderFullResolutionTile(url: URL, state savedState: EditState, region: CGRect,
                                  maximum: Int = 1024, bypassCreative: Bool = false) throws -> CGImage {
        let state = savedState.validated.renderingState
        try Task.checkCancellation()
        guard [region.origin.x, region.origin.y, region.width, region.height].allSatisfy({ $0.isFinite }), region.width > 0, region.height > 0 else { throw PhotoError.renderFailed }
        defer { context.clearCaches(); cinematicGlowGPU?.releaseFrame(); depthLensEngine?.releaseFrame() }
        if sourceURL != url { clearCaches(); sourceURL = url }
        let source: CIImage
        if let rawFilter = RAWDecoder.filter(url) {
            rawFilter.isLensCorrectionEnabled = state.optics.profileCorrection && rawFilter.isLensCorrectionSupported
            guard let decoded = rawFilter.outputImage else { throw PhotoError.unreadable }
            source = decoded
        } else {
            guard let decoded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw PhotoError.unreadable }
            source = decoded
        }
        let normalized = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
        // Compute the requested tile before freezing blend endpoints. A native
        // inspection tile must not retain two full-resolution half-float frames.
        let extent = GeometryRenderer.apply(normalized, settings: state.geometry).extent
        let limit = CGFloat(min(2048, max(64, maximum)))
        let width = min(limit, max(1, extent.width * region.width))
        let height = min(limit, max(1, extent.height * region.height))
        let x = min(extent.maxX-width, max(extent.minX, extent.minX + region.midX*extent.width-width/2))
        let y = min(extent.maxY-height, max(extent.minY, extent.minY + region.midY*extent.height-height/2))
        let bounds = CGRect(x: x, y: y, width: min(width, extent.width), height: min(height, extent.height)).integral.intersection(extent)
        let graph = try adjusted(normalized, state: state, bypassCreative: bypassCreative, presetRegion: bounds)
        try Task.checkCancellation()
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let tile = context.createCGImage(graph, from: bounds, format: .RGBA8, colorSpace: space) else { throw PhotoError.renderFailed }
        try Task.checkCancellation()
        return tile
    }

    private func preview(url: URL, maximum: Int, optics: OpticsSettings) throws -> CGImage {
        let key = PreviewCacheKey(maximum: maximum, profileCorrection: optics.profileCorrection)
        if let image = sources[key] { return image }
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        sourceWidth = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        sourceHeight = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let rawFilter = RAWDecoder.filter(url)
        raw = rawFilter != nil
        let tiff = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let make = tiff?[kCGImagePropertyTIFFMake] as? String
        let model = tiff?[kCGImagePropertyTIFFModel] as? String
        opticsAvailability.camera = [make, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        if opticsAvailability.camera?.isEmpty == true { opticsAvailability.camera = nil }
        opticsAvailability.lens = exif?[kCGImagePropertyExifLensModel] as? String
        opticsAvailability.profileSupported = false
        let result: CGImage
        if let filter = rawFilter {
            opticsAvailability.profileSupported = filter.isLensCorrectionSupported
            filter.isLensCorrectionEnabled = optics.profileCorrection && filter.isLensCorrectionSupported
            let size = filter.nativeSize
            sourceWidth = Int(size.width); sourceHeight = Int(size.height)
            filter.scaleFactor = Float(min(1, Double(maximum) / max(size.width, size.height)))
            guard let output = filter.outputImage,
                  let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
                  let rendered = context.createCGImage(output, from: output.extent, format: .RGBAh, colorSpace: space)
            else { throw PhotoError.unreadable }
            result = rendered
        } else {
            guard let source else { throw PhotoError.unreadable }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maximum,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw PhotoError.unreadable }
            result = thumbnail
        }
        try Task.checkCancellation()
        if maximum > PreviewQuality.high.rawValue {
            sources = sources.filter { $0.key.maximum <= PreviewQuality.high.rawValue }
        }
        sources[key] = result
        return result
    }

    nonisolated static func makeCube(_ state: EditState) throws -> Data {
        let dimension = 32
        let grading = state.colorGrading.isIdentity ? nil : GradingTransform(state.colorGrading)
        let curves = state.curves.isIdentity ? nil : CurveLookup(state.curves)
        var values = [Float]()
        values.reserveCapacity(dimension * dimension * dimension * 4)
        for blue in 0..<dimension {
            try Task.checkCancellation()
            for green in 0..<dimension {
                for red in 0..<dimension {
                    var (r, g, b) = TonalResponse.color(Double(red) / 31, Double(green) / 31, Double(blue) / 31, state: state, curves: curves)
                    if let grading { (r, g, b) = grading.apply(r, g, b) }
                    values.append(contentsOf: [Float(r), Float(g), Float(b), 1])
                }
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }
}
