import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LumoraCore

@Test func aiRevisionPersistsWithoutReplacingTheOriginalOrCreatingADocument() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let original = try aiRevisionFixture(at: root.appendingPathComponent("source.png"), red: 0.1)
    let replacement = try aiRevisionFixture(at: root.appendingPathComponent("replacement.png"), red: 0.8)
    let originalBytes = try Data(contentsOf: original)
    let store = DocumentStore(root: root.appendingPathComponent("Library"))
    var document = try await store.importPhoto(at: original)
    let immutableURL = await store.originalURL(for: document)
    let parameters = AIImageParameters(prompt: "Colorise la photo et préserve le cadrage.", configuration: AIConfiguration(
        provider: .custom, customURL: "http://mac.local:8000/v1/images/edits", customModel: "qwen-edit-2.1"))
    let reference = try await store.addAIImage(at: replacement, to: document, parameters: parameters)
    document.state.aiImage = reference
    try await store.save(document, revision: 1)
    let restored = try await DocumentStore(root: root.appendingPathComponent("Library")).load(document.id)
    #expect(restored.state.aiImage == reference)
    #expect(restored.state.aiImage?.parameters == parameters)
    #expect(try await store.list().count == 1)
    #expect(try Data(contentsOf: immutableURL) == originalBytes)
    let active = await store.editingURL(for: restored)
    #expect(active == reference.url(relativeTo: immutableURL))
    #expect(try Data(contentsOf: active) == Data(contentsOf: replacement))

    let engine = RenderEngine()
    let expected = try await engine.render(url: replacement, state: EditState(), quality: .high)
    let actual = try await engine.render(url: active, state: restored.state, quality: .high)
    #expect(actual.image.dataProvider?.data as Data? == expected.image.dataProvider?.data as Data?)
    let exported = try await engine.export(request: ExportRequest(sourceURL: active, state: restored.state, name: "AI"),
        settings: ExportSettings(format: .png), directory: root.appendingPathComponent("Export"))
    #expect(exported.width == actual.image.width && exported.height == actual.image.height)
    #expect(try Data(contentsOf: immutableURL) == originalBytes)
}

@Test func generatedCopyKeepsParametersInItsDocument() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try aiRevisionFixture(at: root.appendingPathComponent("generated.png"), red: 0.6)
    let library = root.appendingPathComponent("Library")
    let store = DocumentStore(root: library)
    let parameters = AIImageParameters(prompt: "Restore the original colors.", configuration: AIConfiguration(
        provider: .fal, falModel: " blackforestlabs/flux-3/edit-image "))
    let document = try await store.importPhoto(at: source, originalAIParameters: parameters)
    let restored = try await DocumentStore(root: library).load(document.id)
    #expect(restored.originalAIParameters == parameters)
    #expect(restored.originalAIParameters?.model == "blackforestlabs/flux-3/edit-image")
    #expect(restored.state == EditState())
    let original = await store.originalURL(for: restored)
    #expect(try Data(contentsOf: original) == Data(contentsOf: source))
}

@Test func aiRevisionUndoRestoresSettingsAndPresetNeverCarriesPrivateAssets() throws {
    var before = EditState()
    before.exposure = 1.25; before.contrast = 27; before.geometry.straighten = 3
    var after = EditState()
    after.aiImage = AIImageReference(parameters: AIImageParameters(prompt: "A private instruction.", configuration: AIConfiguration()))
    var history = HistoryManager()
    history.begin("AI edit", state: before); history.commit(after)
    #expect(history.undo() == before)
    #expect(history.redo() == after)
    let preset = try #require(Preset(name: "Portable", sections: [.light, .geometry], values: after).validated)
    #expect(preset.values.aiImage == nil)
    let old = try JSONDecoder().decode(EditState.self, from: Data("{\"exposure\":1.25}".utf8))
    #expect(old.aiImage == nil && old.exposure == 1.25)
    let legacyID = UUID()
    let legacy = try JSONDecoder().decode(AIImageReference.self, from: Data("{\"id\":\"\(legacyID)\"}".utf8))
    #expect(legacy.id == legacyID && legacy.parameters == nil)
    let decoded = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(after))
    #expect(decoded == after)
}

@Test func aiRevisionCannotRecreateADeletedDocument() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try aiRevisionFixture(at: root.appendingPathComponent("source.png"), red: 0.2)
    let store = DocumentStore(root: root.appendingPathComponent("Library"))
    let document = try await store.importPhoto(at: source)
    try await store.delete(document.id)
    do { _ = try await store.addAIImage(at: source, to: document); Issue.record("Deleted document must stay deleted") }
    catch { #expect(try await store.list().isEmpty) }
}

private func aiRevisionFixture(at url: URL, red: CGFloat) throws -> URL {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
        bytesPerRow: 256, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return url
}
