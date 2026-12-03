import Foundation
import CoreImage
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LumoraCore

@Test func presetRenderBlendRemembersEndpointsAcrossSaveAndUndo() throws {
    var before = EditState(); before.exposure = -1
    var after = before; after.exposure = 1; after.contrast = 40
    let id = UUID()
    let full = PresetIntensity.state(from: before, to: after, percent: 100, presetID: id)
    let restored = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(full))
    let recipe = try #require(restored.presetBlend)
    #expect(recipe.before == before && recipe.after == after && recipe.presetID == id)
    #expect(recipe.matches(restored))
    var history = HistoryManager()
    history.begin("Preset amount", state: restored)
    var partial = restored
    for percent in [80.0, 25, 50] {
        partial = PresetIntensity.state(from: recipe.before, to: recipe.after, percent: percent, presetID: id)
    }
    history.commit(partial)
    #expect(history.undoStack.count == 1)
    #expect(history.undo() == restored && history.redo() == partial)
    #expect(partial.exposure == after.exposure && partial.contrast == after.contrast)
    #expect(PresetIntensity.state(from: recipe.before, to: recipe.after, percent: 0).renderingState == before)
    #expect(full.renderingState == after)
    var zero = PresetIntensity.state(from: before, to: after, percent: 0, presetID: id)
    #expect(zero.presetBlend?.matches(zero) == true)
    zero.exposure = -0.3
    #expect(zero.renderingState.exposure == -0.3)
    #expect(zero.presetBlend?.matches(zero) == false)
    var edited = partial; edited.exposure = 0.3
    #expect(!recipe.matches(edited))
}

@Test func presetRenderBlendMixesFinishedPixelsWithoutAccumulationAndExports() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try blendFixture(root: root)
    let engine = RenderEngine()
    var before = EditState(); before.exposure = -1
    var after = before; after.exposure = 1
    let start = try await engine.render(url: source, state: before, quality: .high)
    let end = try await engine.render(url: source, state: after, quality: .high)
    let a = try blendPixels(start.image), b = try blendPixels(end.image)
    for percent in [0.0, 100, 25, 75, 50, 25] {
        let state = PresetIntensity.state(from: before, to: after, percent: percent)
        let output = try await engine.render(url: source, state: state, quality: .high)
        let actual = try blendPixels(output.image)
        let delta = blendError(actual, a, b, fraction: percent/100)
        #expect(delta <= 2, "Rendered mix at \(percent)% differs by \(delta)")
        if percent == 0 { #expect(output.image.dataProvider?.data as Data? == start.image.dataProvider?.data as Data?) }
        if percent == 100 { #expect(output.image.dataProvider?.data as Data? == end.image.dataProvider?.data as Data?) }
    }
    let half = PresetIntensity.state(from: before, to: after, percent: 50)
    let rendered = try await engine.render(url: source, state: half, quality: .high)
    let exported = try await engine.export(request: ExportRequest(sourceURL: source, state: half, name: "mix"),
        settings: ExportSettings(format: .png), directory: root.appendingPathComponent("Export"))
    let decoded = try #require(CGImageSourceCreateWithURL(exported.url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
    let preview = try blendPixels(rendered.image), native = try blendPixels(image)
    #expect(zip(preview,native).map { abs(Int($0)-Int($1)) }.max() ?? 0 <= 2)
    let tile = try await engine.renderFullResolutionTile(url: source, state: half,
        region: CGRect(x: 0, y: 0, width: 1, height: 1))
    let tilePixels = try blendPixels(tile)
    #expect(tile.width == rendered.image.width && tile.height == rendered.image.height)
    #expect(zip(tilePixels,preview).map { abs(Int($0)-Int($1)) }.max() ?? 0 <= 2)
    let region = CGRect(x: 0.5, y: 0.25, width: 0.5, height: 0.5)
    let detail = try await engine.renderFullResolutionTile(url: source, state: half, region: region)
    let reference = try #require(rendered.image.cropping(to: CGRect(x: 48, y: 16, width: 48, height: 32)))
    let detailPixels = try blendPixels(detail), referencePixels = try blendPixels(reference)
    #expect(detail.width == 48 && detail.height == 32)
    #expect(zip(detailPixels,referencePixels).map { abs(Int($0)-Int($1)) }.max() ?? 0 <= 2)
}

@Test func presetRenderBlendIncludesCurvesMasksAndCreativeEffects() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try blendFixture(root: root), engine = RenderEngine()
    let before = EditState()
    var after = before
    _ = after.curves.rgb.add(x: 0.4, y: 0.5)
    var mask = LocalMask(name: "Local exposure", components: [MaskComponent(shape: .radial(RadialGradientMask()))])
    mask.adjustments.set(.exposure, to: 0.5)
    after.masks = [mask]
    after.creative.effects = [CreativeFXPreset.initialEffect(for: .filmEmulation)]
    let a = try blendPixels(try await engine.render(url: source, state: before, quality: .high).image)
    let b = try blendPixels(try await engine.render(url: source, state: after, quality: .high).image)
    let half = PresetIntensity.state(from: before, to: after, percent: 50)
    #expect(half.masks == after.masks && half.creative == after.creative && half.curves == after.curves)
    let pixels = try blendPixels(try await engine.render(url: source, state: half, quality: .high).image)
    let maximum = blendError(pixels, a, b, fraction: 0.5)
    #expect(maximum <= 3)
}

@Test func subsequentPresetsKeepUnrelatedPartialLookAndCompactCompletedRecipes() {
    let before = EditState()
    var after = before; after.exposure = 1
    let partial = PresetIntensity.state(from: before, to: after, percent: 30)
    var value = EditState(); value.temperature = 20
    let color = Preset(name: "Color", sections: [.color], values: value)
    let next = color.applying(to: partial)
    #expect(next.presetBlend?.percent == 30)
    #expect(next.presetBlend?.before.temperature == 20 && next.presetBlend?.after.temperature == 20)
    var lightValues = EditState(); lightValues.exposure = 2
    let light = Preset(name: "Light", sections: [.light], values: lightValues)
    #expect(light.applying(to: partial).renderingState.exposure == 2)
    var state = before
    for _ in 0..<50 {
        state = PresetIntensity.state(from: state, to: light.applying(to: state), percent: 100)
    }
    #expect(state.presetBlend?.before.presetBlend == nil && state.presetBlend?.after.presetBlend == nil)
}

@Test func presetRenderBlendEyesAndMemoryConsiderBothEndpoints() throws {
    var before = EditState(); before.exposure = -1; before.detail.blur = 10
    var after = EditState(); after.exposure = 1
    var mixed = PresetIntensity.state(from: before, to: after, percent: 50)
    mixed.suspendedSections = [.light, .effects]
    let active = mixed.renderingState
    #expect(active.presetBlend?.before.exposure == 0 && active.presetBlend?.after.exposure == 0)
    #expect(active.presetBlend?.before.detail.blur == 0)
    #expect(PreviewMemoryBudget.sourceLimit(for: mixed) == 2048)
    let budget = ExportMemoryBudget(source: CGSize(width: 6000, height: 4000), cropped: CGSize(width: 6000, height: 4000),
        isRAW: false, state: mixed)
    #expect(throws: ExportError.self) { try budget.workingScale(requestedLongEdge: 6000, availableBytes: 500_000_000) }
}

@Test func presetRenderBlendPersistsInThePhotoAndKeepsCropAligned() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try blendFixture(root: root)
    let store = DocumentStore(root: root.appendingPathComponent("Library"))
    var document = try await store.importPhoto(at: source)
    let before = EditState()
    var after = before; after.geometry.aspect = .square; after.geometry.cropZoom = 15; after.exposure = 0.5
    document.state = PresetIntensity.state(from: before, to: after, percent: 50, presetID: UUID())
    try await store.save(document, revision: 1)
    let restored = try await DocumentStore(root: root.appendingPathComponent("Library")).load(document.id)
    #expect(restored.state == document.state)
    let engine = RenderEngine()
    let mixed = try await engine.render(url: source, state: restored.state, quality: .high)
    let end = try await engine.render(url: source, state: after, quality: .high)
    #expect(mixed.image.width == end.image.width && mixed.image.height == end.image.height)
    let zero = PresetIntensity.state(from: before, to: after, percent: 0)
    let start = try await engine.render(url: source, state: zero, quality: .high)
    #expect(start.image.width == 96 && start.image.height == 64)
    // Reusing the endpoint cache preserves identical pixels for a cropped image.
    let repeated = try await engine.render(url: source, state: document.state, quality: .high)
    #expect(mixed.image.dataProvider?.data as Data? == repeated.image.dataProvider?.data as Data?)
}

@Test func presetRenderBlendFadesClippedHighlightsAsTheyAppearInTheEditor() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try blendFixture(root: root), engine = RenderEngine()
    let before = EditState()
    var after = before; after.exposure = 8
    let a = try blendPixels(try await engine.render(url: source, state: before, quality: .high).image,
                            space: CGColorSpace.displayP3)
    let b = try blendPixels(try await engine.render(url: source, state: after, quality: .high).image,
                            space: CGColorSpace.displayP3)
    let state = PresetIntensity.state(from: before, to: after, percent: 50)
    let pixels = try blendPixels(try await engine.render(url: source, state: state, quality: .high).image,
                                 space: CGColorSpace.displayP3)
    #expect(blendError(pixels,a,b,fraction: 0.5) <= 2)
}

@Test func presetRenderBlendFreezesGPUFramesBeforeTexturesAreReused() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try blendFixture(root: root), engine = RenderEngine()
    var before = EditState(); before.effects.cinematicGlowIntensity = 20
    var after = before; after.effects.cinematicGlowIntensity = 70; after.exposure = 1
    let a = try blendPixels(try await engine.render(url: source, state: before, quality: .high).image,
                            space: CGColorSpace.displayP3)
    let b = try blendPixels(try await engine.render(url: source, state: after, quality: .high).image,
                            space: CGColorSpace.displayP3)
    let state = PresetIntensity.state(from: before, to: after, percent: 50)
    for _ in 0..<2 {
        let pixels = try blendPixels(try await engine.render(url: source, state: state, quality: .high).image,
                                     space: CGColorSpace.displayP3)
        #expect(blendError(pixels,a,b,fraction: 0.5) <= 2)
    }
}

private func blendFixture(root: URL) throws -> URL {
    let context = try #require(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 96*4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.12, green: 0.2, blue: 0.08, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
    context.setFillColor(CGColor(red: 0.2, green: 0.12, blue: 0.09, alpha: 1))
    context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
    let image = try #require(context.makeImage()), url = root.appendingPathComponent("fixture.png")
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return url
}
private func blendPixels(_ image: CGImage, space: CFString = CGColorSpace.sRGB) throws -> [UInt8] {
    let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!])
    var bytes = [UInt8](repeating: 0, count: image.width*image.height*4)
    context.render(CIImage(cgImage: image), toBitmap: &bytes, rowBytes: image.width*4,
        bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height), format: .RGBA8,
        colorSpace: CGColorSpace(name: space))
    return bytes
}

private func blendError(_ actual: [UInt8], _ before: [UInt8], _ after: [UInt8], fraction: Double) -> Double {
    guard actual.count == before.count && before.count == after.count else { return .infinity }
    var maximum = 0.0
    for i in actual.indices where i % 4 != 3 {
        let expected = Double(before[i]) * (1-fraction) + Double(after[i]) * fraction
        maximum = max(maximum, abs(Double(actual[i]) - expected))
    }
    return maximum
}
