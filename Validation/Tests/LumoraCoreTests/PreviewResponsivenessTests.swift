import Foundation
import CoreImage
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LumoraCore

private actor RenderGate {
    private var running: [Int: CheckedContinuation<Int, Error>] = [:]
    private var started: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private(set) var maximumConcurrent = 0
    func render(_ input: Int) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            running[input] = continuation
            maximumConcurrent = max(maximumConcurrent, running.count)
            started.insert(input)
            waiters.removeValue(forKey: input)?.resume()
        }
    }
    func waitForStart(_ input: Int) async {
        if started.contains(input) { return }
        await withCheckedContinuation { waiters[input] = $0 }
    }
    func release(_ input: Int) { running.removeValue(forKey: input)?.resume(returning: input) }
    func fail(_ input: Int) { running.removeValue(forKey: input)?.resume(throwing: PhotoError.renderFailed) }
}

@MainActor @Test(.timeLimit(.minutes(1)))
func previewSchedulerDeliversDuringContinuousInputAndSkipsTheBacklog() async throws {
    let gate = RenderGate()
    let (stream, continuation) = AsyncStream<Int>.makeStream()
    var delivered = stream.makeAsyncIterator()
    let scheduler = LatestRenderScheduler<Int, Int>(minimumInterval: .zero,
        render: { try await gate.render($0) },
        completed: { _, result in if case .success(let value) = result { continuation.yield(value) } })
    scheduler.submit(0)
    await gate.waitForStart(0)
    for value in 1...100 { scheduler.submit(value) }
    await gate.release(0)
    #expect(await delivered.next() == 0, "A completed frame is visible even while newer input is pending")
    await gate.waitForStart(100)
    await gate.release(100)
    #expect(await delivered.next() == 100)
    #expect(await gate.maximumConcurrent == 1)
    continuation.finish()
}

@MainActor @Test(.timeLimit(.minutes(1)))
func previewSchedulerRejectsAnInvalidatedPhotoAndContinuesAfterErrors() async throws {
    let gate = RenderGate()
    let (stream, continuation) = AsyncStream<Int>.makeStream()
    var delivered = stream.makeAsyncIterator()
    let scheduler = LatestRenderScheduler<Int, Int>(minimumInterval: .zero,
        render: { try await gate.render($0) },
        completed: { input, result in
            switch result { case .success(let value): continuation.yield(value)
            case .failure: continuation.yield(-input) }
        })
    scheduler.submit(1)
    await gate.waitForStart(1)
    scheduler.submit(2)
    scheduler.cancel()
    scheduler.submit(3)
    await gate.waitForStart(3)
    await gate.release(1)
    await gate.release(3)
    #expect(await delivered.next() == 3, "The old photo and its pending frame must never be published")
    scheduler.submit(4)
    await gate.waitForStart(4)
    scheduler.submit(5)
    await gate.fail(4)
    #expect(await delivered.next() == -4)
    await gate.waitForStart(5)
    await gate.release(5)
    #expect(await delivered.next() == 5)
    continuation.finish()
}

@Test func colorCubeIgnoresDocumentAndSpatialStateWithoutChangingItsPixels() throws {
    var state = EditState()
    state.contrast = 23; state.highlights = 10; state.shadows = -12; state.whites = 9; state.blacks = 8
    state.vibrance = 20; state.saturation = 3
    _ = state.curves.rgb.add(x: 0.4, y: 0.5)
    state.exposure = 1.5; state.temperature = 20; state.tint = -7
    state.aiImage = AIImageReference()
    state.geometry.cropZoom = 10; state.effects.grain = 20
    state.masks = [LocalMask(name: "Mask", components: [])]
    let expected = try RenderEngine.makeCube(state)
    let key = DevelopmentRenderer.colorCubeState(for: state)
    #expect(try RenderEngine.makeCube(key) == expected)
    #expect(key.exposure == 0 && key.temperature == 0 && key.aiImage == nil && key.masks.isEmpty)
    var identity = EditState()
    identity.aiImage = AIImageReference()
    identity.presetBlend = PresetRenderBlend(before: EditState(), after: state, percent: 40)
    #expect(DevelopmentRenderer.colorCubeState(for: identity) == EditState())
    identity.highlights = -70
    #expect(DevelopmentRenderer.colorCubeState(for: identity).highlights == 0)
}

@Test func repeatedMaskedFramesReuseTheSameColorCubesAndRemainIdentical() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("source.png")
    let context = CIContext()
    let input = CIImage(color: CIColor(red: 0.12, green: 0.18, blue: 0.09))
        .cropped(to: CGRect(x: 0, y: 0, width: 6000, height: 4000))
    let image = try #require(context.createCGImage(input, from: input.extent))
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    var state = EditState(); state.contrast = 15
    for value in [10.0, 20, 30] {
        var mask = LocalMask(name: "Mask", components: [MaskComponent(shape: .radial(RadialGradientMask()))])
        mask.adjustments.contrast = value
        state.masks.append(mask)
    }
    let engine = RenderEngine()
    let first = try await engine.render(url: url, state: state, quality: .interactive)
    #expect(first.sourceWidth == 6000 && first.sourceHeight == 4000)
    #expect(max(first.image.width, first.image.height) <= 960)
    let count = await engine.colorLUTBuildCount
    #expect(count == 4)
    let warmStarted = ContinuousClock.now
    let repeated = try await engine.render(url: url, state: state, quality: .interactive)
    #expect(await engine.colorLUTBuildCount == count, "Base and masks must not evict each other after every frame")
    #expect(first.image.dataProvider?.data as Data? == repeated.image.dataProvider?.data as Data?)
    print("24 MP / 3 masks: warm preview \(warmStarted.duration(to: .now)), LUT builds \(await engine.colorLUTBuildCount - count)")
    state.exposure = 0.2
    _ = try await engine.render(url: url, state: state, quality: .interactive)
    #expect(await engine.colorLUTBuildCount == count, "Exposure is applied upstream and must not rebuild any LUT")
    // Compare the warm cached result with a fresh engine using the same numeric state.
    let cached = try await engine.render(url: url, state: state, quality: .high)
    let fresh = try await RenderEngine().render(url: url, state: state, quality: .high)
    #expect(cached.image.dataProvider?.data as Data? == fresh.image.dataProvider?.data as Data?)
}

@Test func neutralColorCubeForAIImagesKeepsItsEstablishedPixelResult() throws {
    var state = EditState(); state.aiImage = AIImageReference()
    let input = CIImage(color: CIColor(red: 0.2, green: 0.1, blue: 1.2))
        .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
    let identity = try RenderEngine.makeCube(EditState())
    let bounded = try HighlightRecoveryRenderer.bounded(input)
    let reference = try #require(CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
        kCIInputImageKey: bounded, "inputCubeDimension": 32, "inputCubeData": identity,
        "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!
    ])?.outputImage)
    let expected = try HighlightRecoveryRenderer.restoring(reference, from: input)
    let actual = try DevelopmentRenderer.apply(input, state: state, cube: { try RenderEngine.makeCube($0) })
    let context = CIContext(), color = CGColorSpace(name: CGColorSpace.displayP3)!
    let first = try #require(context.createCGImage(expected, from: input.extent, format: .RGBA8, colorSpace: color))
    let last = try #require(context.createCGImage(actual, from: input.extent, format: .RGBA8, colorSpace: color))
    #expect(first.dataProvider?.data as Data? == last.dataProvider?.data as Data?)
}
