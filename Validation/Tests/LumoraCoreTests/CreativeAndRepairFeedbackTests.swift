import CoreImage
import Foundation
import Testing
@testable import LumoraCore

private func renderedPixels(_ image: CIImage) -> [Float] {
    let e = image.extent.integral
    var pixels = [Float](repeating: 0, count: Int(e.width * e.height * 4))
    CIContext(options: [.cacheIntermediates: false]).render(image, toBitmap: &pixels,
        rowBytes: Int(e.width) * 16, bounds: e, format: .RGBAf,
        colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    return pixels
}

@Test func eraserBrushMatchesFingerAtFitZoomAndAfterCropRotation() {
    let point = MaskPoint(x: 0.5, y: 0.5)
    let fit = HealingGeometry(size: .init(width: 1200, height: 1800), settings: .init())
    let radius = fit.brushRadius(diameter: 44, at: point, viewport: .init(width: 360, height: 540))
    #expect(abs(radius - 22.0/360) < 0.000001)
    let zoomed = fit.brushRadius(diameter: 44, at: point, viewport: .init(width: 1080, height: 1620))
    #expect(abs(zoomed * 3 - radius) < 0.000001)
    for rotation in 0...3 {
        var geometry = GeometrySettings()
        geometry.quarterTurns = rotation
        geometry.cropZoom = 40
        geometry.flipHorizontal = true
        let map = HealingGeometry(size: .init(width: 1200, height: 1800), settings: geometry)
        let scale = 360 / map.outputSize.width
        let viewport = CGSize(width: map.outputSize.width * scale, height: map.outputSize.height * scale)
        let r = map.brushRadius(diameter: 44, at: point, viewport: viewport)
        let center = map.canonical(point)
        let a = map.display(.init(x: center.x-r, y: center.y))
        let b = map.display(.init(x: center.x+r, y: center.y))
        let screenWidth = hypot((b.x-a.x)*viewport.width, (b.y-a.y)*viewport.height)
        #expect(abs(screenWidth-44) < 0.01)
    }
}

@Test func largeEraserAreasRemainLargeAndCanUseReconstructionWithoutASource() throws {
    var correction = ManualBlemishCorrection(targetCenter: .init(x: 0.5, y: 0.5),
        targetRadius: 0.2, sourceCenter: .init(x: 0.5, y: 0.5))
    correction.targetStrokes = [.init(points: [.init(x: 0.5, y: 0.5)], radius: 0.15, erase: false)]
    #expect(correction.validated.targetRadius == 0.05)
    correction.generalRepair = true
    #expect(correction.validated.targetRadius == 0.2)
    #expect(correction.validated.targetStrokes?.first?.radius == 0.15)
    let background = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128))
    let analysis = try ManualHealingAnalysis.prepare(background, masks: nil, context: CIContext())
    let sampled = try analysis.proposeRepair(at: .init(x: 0.5, y: 0.5), radius: 0.4, existing: [])
    let proposal = try #require(sampled)
    #expect(proposal.correction.confidence == 0)
    #expect(ImageRepair.needsInpainting(proposal.correction))
}

@Test func presetAmountUsesFixedEndpointsAndPreservesUnchangedSettings() throws {
    var before = EditState()
    before.exposure = -1
    before.detail.blur = 13
    var after = before
    after.exposure = 1
    after.contrast = 40
    #expect(PresetIntensity.state(from: before, to: after, percent: 0).renderingState == before)
    #expect(PresetIntensity.state(from: before, to: after, percent: 100).renderingState == after)
    let middle = PresetIntensity.state(from: before, to: after, percent: 50)
    #expect(middle.exposure == 1 && middle.contrast == 40)
    #expect(middle.detail.blur == 13)
    #expect(middle.effects == before.effects)
    #expect(try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(middle)) == middle)
}

@Test func presetAmountDoesNotApplyMaskStrengthTwiceOrDropCreativeEffects() {
    let before = EditState()
    var after = before
    var mask = LocalMask(name: "Local exposure", components: [])
    mask.adjustments.set(.exposure, to: 2)
    after.masks = [mask]
    let middle = PresetIntensity.state(from: before, to: after, percent: 50)
    #expect(middle.masks[0].adjustments.editState.exposure == 2)
    #expect(middle.masks[0].opacity == mask.opacity)
    var full = before
    full.creative.effects = (0..<32).map { _ in CreativeFXPreset.initialEffect(for: .grain) }
    after.creative.effects = [CreativeFXPreset.initialEffect(for: .filmEmulation)]
    #expect(PresetIntensity.canBlend(full, after))
}

@Test func generatedRepairFinishesTheSameUndoOperation() {
    let before = EditState()
    var pending = before
    let correction = ManualBlemishCorrection(targetCenter: .init(x: 0.5, y: 0.5),
        targetRadius: 0.05, sourceCenter: .init(x: 0.2, y: 0.2))
    pending.repairs = [ImageRepair(correction: correction, usesInpainting: true)]
    var completed = pending
    completed.repairs[0].patchPNG = Data([1, 2, 3])
    var history = HistoryManager()
    history.begin("Repair area", state: before)
    history.commit(pending)
    history.completeDerivedResult(from: pending, to: completed)
    #expect(history.undo() == before)
    #expect(history.redo() == completed)
}

@Test func autoAnalysisKeyIncludesRepairs() {
    let url = URL(fileURLWithPath: "/tmp/repair-auto-fixture.png")
    let before = EditState()
    var after = before
    after.repairs = [ImageRepair(correction: .init(targetCenter: .init(x: 0.5, y: 0.5),
        targetRadius: 0.02, sourceCenter: .init(x: 0.3, y: 0.3)))]
    #expect(AutoAnalysisKey(url: url, version: "1", state: before, maskID: nil)
        != AutoAnalysisKey(url: url, version: "1", state: after, maskID: nil))
}

@Test func modernGrainRemainsVisibleAtPreviewAndExportSizes() throws {
    for width in [640, 2048, 4000] {
        let input = CIImage(color: CIColor(red: 0.46, green: 0.46, blue: 0.46))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: width/2))
        var old = CreativeFXPreset.initialEffect(for: .grain)
        old.lookVersion = 1
        let modern = CreativeFXPreset.initialEffect(for: .grain)
        func rms(_ effect: CreativeEffect) throws -> Double {
            let image = try GrainEffectRenderer().apply(input, effect: effect)
            let crop = image.cropped(to: CGRect(x: width/2-64, y: width/4-64, width: 128, height: 128))
            let pixels = renderedPixels(crop)
            let reference = renderedPixels(input.cropped(to: crop.extent))
            return sqrt(stride(from: 0, to: pixels.count, by: 4).reduce(0.0) {
                $0 + pow(Double(pixels[$1]-reference[$1]), 2)
            } / Double(pixels.count/4))
        }
        let modernRMS = try rms(modern), oldRMS = try rms(old)
        print("GRAIN", width, "modern RMS", modernRMS, "legacy RMS", oldRMS)
        #expect(modernRMS > oldRMS * 1.8)
        #expect(modernRMS > 0.003)
    }
}

@Test func modernFilmLookHasStrongerResponseAndLegacyDecodesUnchanged() throws {
    let oldJSON = Data(#"{"kind":"filmEmulation","parameters":{"amount":75}}"#.utf8)
    let old = try JSONDecoder().decode(CreativeEffect.self, from: oldJSON)
    #expect(old.lookVersion == 1)
    var modern = CreativeFXPreset.initialEffect(for: .filmEmulation)
    var legacy = modern
    legacy.lookVersion = 1
    let input = CIImage(color: CIColor(red: 0.38, green: 0.2, blue: 0.09))
        .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
    let reference = renderedPixels(input)
    func difference(_ effect: CreativeEffect) throws -> Double {
        let pixels = renderedPixels(try FilmEmulationRenderer().apply(input, effect: effect))
        return zip(pixels, reference).reduce(0.0) { $0 + abs(Double($1.0-$1.1)) }
    }
    #expect(try difference(modern) > difference(legacy))
    modern["amount"] = 0
    #expect(try difference(modern) == 0)
}

@Test func generalRepairFindsASourceWithoutFaceOrSkinAnalysis() throws {
    let input = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.2))
        .cropped(to: CGRect(x: 0, y: 0, width: 256, height: 192))
    let analysis = try ManualHealingAnalysis.prepare(input, masks: nil, context: CIContext())
    let sampled = try analysis.proposeRepair(at: .init(x: 0.5, y: 0.5), radius: 0.02, existing: [])
    let proposal = try #require(sampled)
    #expect(proposal.correction.generalRepair == true)
    #expect(proposal.correction.targetCenter == MaskPoint(x: 0.5, y: 0.5))
    #expect(!ImageRepair.needsInpainting(proposal.correction))
    let repaired = try ImageRepairRenderer.apply(input, repairs: [ImageRepair(correction: proposal.correction)])
    let finite = renderedPixels(repaired).allSatisfy { $0.isFinite }
    #expect(finite)
}

@Test func inpaintingReconstructsOnlyTheSelectedRegionAndPersistsThePatch() async throws {
    guard ProcessInfo.processInfo.environment["LUMORA_INPAINT_MODEL_PATH"] != nil else { return }
    let background = CIImage(color: CIColor(red: 0.25, green: 0.45, blue: 0.3))
        .cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
    let object = CIImage(color: CIColor(red: 0.9, green: 0.02, blue: 0.02))
        .cropped(to: CGRect(x: 144, y: 344, width: 32, height: 32))
    let image = object.composited(over: background)
    var correction = ManualBlemishCorrection(targetCenter: .init(x: 160.0/512, y: 1-360.0/512),
        targetRadius: 0.05, sourceCenter: .init(x: 0.2, y: 0.2))
    correction.generalRepair = true
    correction.feather = 0.15
    let (png, rect) = try InpaintingRenderer.generate(image, correction: correction, context: CIContext())
    let repair = ImageRepair(correction: correction, patchPNG: png, patchRect: rect, usesInpainting: true)
    let output = try ImageRepairRenderer.apply(image, repairs: [repair])
    let before = renderedPixels(image), after = renderedPixels(output)
    let targetPixel = CGRect(x: 160, y: 360, width: 1, height: 1)
    let beforeCenter = renderedPixels(image.cropped(to: targetPixel))[0]
    let afterCenter = renderedPixels(output.cropped(to: targetPixel))[0]
    #expect(afterCenter < beforeCenter - 0.2)
    #expect(abs(after[0]-before[0]) < 0.0003)
    #expect(abs(after[1]-before[1]) < 0.0003)
    var state = EditState()
    state.repairs = [repair]
    #expect(try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(state)) == state)

    // The exported pixels must use the saved patch without running the model again.
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sourceURL = directory.appendingPathComponent("source.png")
    try CIContext().writePNGRepresentation(of: image, to: sourceURL, format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    var settings = ExportSettings(); settings.format = .png; settings.maximumDimension = 512
    settings.colorSpace = .sRGB
    let engine = RenderEngine()
    for rotation in [0, 1] {
        state.geometry.quarterTurns = rotation
        let exported = try await engine.export(request: .init(sourceURL: sourceURL, state: state,
            name: "repaired-\(rotation)"), settings: settings, directory: directory)
        let saved = try #require(CIImage(contentsOf: exported.url))
        let pixels = renderedPixels(saved)
        let expected = renderedPixels(GeometryRenderer.apply(output, settings: state.geometry))
        let meanError = zip(pixels, expected).reduce(0.0) { $0 + abs(Double($1.0-$1.1)) } / Double(pixels.count)
        #expect(meanError < 0.005)
        #expect(pixels.allSatisfy { $0.isFinite })
    }
}

@Test func eraserCoversTheMarkedEdgeWithoutDesaturatingTheReplacement() throws {
    let bounds = CGRect(x: 0, y: 0, width: 128, height: 128)
    let background = CIImage(color: CIColor(red: 0.06, green: 0.35, blue: 0.21)).cropped(to: bounds)
    let object = CIImage(color: CIColor(red: 0.26, green: 0.26, blue: 0.26))
        .cropped(to: CGRect(x: 52, y: 60, width: 24, height: 8))
    let image = object.composited(over: background)
    var correction = ManualBlemishCorrection(targetCenter: .init(x: 0.5, y: 0.5),
        targetRadius: 13.0 / 128, sourceCenter: .init(x: 0.22, y: 0.5))
    correction.generalRepair = true
    let old = try ImageRepairRenderer.apply(image, repairs: [.init(correction: correction)])
    correction.version = 3
    let updated = try ImageRepairRenderer.apply(image, repairs: [.init(correction: correction)])
    let reference = renderedPixels(background)
    let oldPixels = renderedPixels(old), newPixels = renderedPixels(updated)
    let edge = (64 * 128 + 75) * 4
    let outside = (64 * 128 + 83) * 4
    #expect(abs(oldPixels[edge] - reference[edge]) > 0.025)
    for component in 0..<4 {
        #expect(abs(newPixels[edge + component] - reference[edge + component]) < 0.004)
        #expect(abs(newPixels[outside + component] - reference[outside + component]) < 0.0001)
    }
}

@Test func eraserRejectsGraySourceInteriorEvenWhenItsPerimeterMatches() throws {
    let size = 160
    let color: [Float] = [0.07, 0.32, 0.19, 1]
    let gray: [Float] = [0.25, 0.25, 0.25, 1]
    var pixels = [Float]()
    for y in 0..<size {
        for x in 0..<size {
            let object = hypot(Double(x - 80), Double(y - 80)) < 9
            let distractor = hypot(Double(x - 105), Double(y - 80)) < 10
            pixels.append(contentsOf: object || distractor ? gray : color)
        }
    }
    let analysis = ManualHealingAnalysis(width: size, height: size, pixels: pixels, skin: [], faceWidthFraction: 0)
    let proposal = try #require(try analysis.proposeRepair(at: .init(x: 0.5, y: 0.5),
        radius: 10.0 / 160, existing: []))
    #expect(proposal.correction.confidence > 0.85)
    let source = proposal.correction.sourceCenter
    #expect(hypot(source.x * 160 - 105, source.y * 160 - 80) >= 20)
}

@Test func offlineEraserMaskCoversTheMarkedEdgeAtFullStrength() throws {
    let extent = CGRect(x: 0, y: 0, width: 128, height: 128)
    let original = CIImage(color: .gray).cropped(to: extent)
    let repaired = CIImage(color: CIColor(red: 0.05, green: 0.45, blue: 0.24)).cropped(to: extent)
    let ci = CIContext()
    let data = try #require(ci.pngRepresentation(of: repaired, format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    var correction = ManualBlemishCorrection(targetCenter: .init(x: 0.5, y: 0.5),
        targetRadius: 13.0 / 128, sourceCenter: .init(x: 0.5, y: 0.5))
    correction.generalRepair = true
    correction.version = 3
    let repair = ImageRepair(correction: correction, patchPNG: data,
        patchRect: CGRect(x: 0, y: 0, width: 1, height: 1), usesInpainting: true)
    let updated = try ImageRepairRenderer.apply(original, repairs: [repair])
    let expected = renderedPixels(try #require(CIImage(data: data)))
    let actual = renderedPixels(updated)
    let edge = (64 * 128 + 75) * 4
    let outside = (64 * 128 + 85) * 4
    #expect(abs(actual[edge + 1] - expected[edge + 1]) < 0.004)
    #expect(actual[outside + 1] == renderedPixels(original)[outside + 1])
}
