import CoreImage
import Foundation
import Testing
@testable import LumoraCore

private func coveragePixels(_ image: CGImage) -> [Float] {
    var result = [Float](repeating: 0, count: image.width * image.height * 4)
    CIContext().render(CIImage(cgImage: image), toBitmap: &result, rowBytes: image.width * 16,
        bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height), format: .RGBAf,
        colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    return result
}

@Test func mixerCoverageUsesSmoothCyclicBandsAndIgnoresNeutralPixels() {
    #expect(ColorMixerCoverage.weight(red: 1, green: 0, blue: 0, channel: .red) == 1)
    #expect(ColorMixerCoverage.weight(red: 1, green: 0, blue: 0, channel: .blue) == 0)
    #expect(ColorMixerCoverage.weight(red: 0.5, green: 0.5, blue: 0.5, channel: .red) == 0)
    let color = HSLColor(hue: 15, saturation: 1, lightness: 0.5).rgb
    let a = ColorMixerCoverage.weight(red: color.0, green: color.1, blue: color.2, channel: .red)
    let b = ColorMixerCoverage.weight(red: color.0, green: color.1, blue: color.2, channel: .orange)
    #expect(abs(a - 0.5) < 1e-8 && abs(a + b - 1) < 1e-8)
    let wrap = HSLColor(hue: 359.999, saturation: 1, lightness: 0.5).rgb
    #expect(ColorMixerCoverage.weight(red: wrap.0, green: wrap.1, blue: wrap.2, channel: .red) > 0.999)
}

@Test func mixerCoverageSourceIsStableWhileTheSelectedMixerChanges() {
    let url = URL(fileURLWithPath: "/tmp/mixer-coverage-key.png")
    var state = EditState()
    let before = MixerCoverageSource(url: url, state: state, maskID: nil)
    state.colorMixer[.red].hue = 80
    #expect(before == MixerCoverageSource(url: url, state: state, maskID: nil))
    state.temperature = 35
    #expect(before != MixerCoverageSource(url: url, state: state, maskID: nil))
    var mask = LocalMask(name: "Selected", components: [])
    state.masks = [mask]
    let localBefore = MixerCoverageSource(url: url, state: state, maskID: mask.id)
    mask.adjustments.colorMixer[.green].saturation = -40
    state.masks = [mask]
    #expect(localBefore == MixerCoverageSource(url: url, state: state, maskID: mask.id))
}

@Test func mixerCoverageFollowsTheActiveMaskAndDoesNotChangeRenderedPixels() async throws {
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("green.png")
    let source = CIImage(color: CIColor(red: 0, green: 0.8, blue: 0))
        .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 96))
    try CIContext().writePNGRepresentation(of: source, to: url, format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    var state = EditState()
    var radial = RadialGradientMask()
    radial.center = .init(x: 0.25, y: 0.25); radial.radiusX = 0.18; radial.radiusY = 0.18
    let mask = LocalMask(name: "Top left", components: [MaskComponent(shape: .radial(radial))])
    state.masks = [mask]
    state.geometry.quarterTurns = 1; state.geometry.flipHorizontal = true; state.geometry.cropZoom = 10
    let engine = RenderEngine()
    let before = try await engine.render(url: url, state: state, quality: .interactive)
    let request = MixerCoverageRequest(source: .init(url: url, state: state, maskID: mask.id), channel: .green)
    let overlay = try await engine.mixerCoverage(request)
    let map = HealingGeometry(size: .init(width: 128, height: 96), settings: state.geometry)
    func alpha(at point: MaskPoint) -> Float {
        let p = map.display(point)
        let area = CGRect(x: floor(p.x * Double(overlay.width)), y: floor((1-p.y) * Double(overlay.height)), width: 1, height: 1)
        var rgba = [Float](repeating: 0, count: 4)
        CIContext().render(CIImage(cgImage: overlay).cropped(to: area), toBitmap: &rgba, rowBytes: 16,
            bounds: area, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        return rgba[3]
    }
    #expect(alpha(at: .init(x: 0.25, y: 0.25)) > 0.55)
    #expect(alpha(at: .init(x: 0.75, y: 0.75)) < 0.01)
    let after = try await engine.render(url: url, state: state, quality: .interactive)
    #expect(coveragePixels(before.image) == coveragePixels(after.image))
    state.masks[0].isVisible = false
    let hidden = try await engine.mixerCoverage(.init(source: .init(url: url, state: state, maskID: mask.id), channel: .green))
    let hiddenPixels = coveragePixels(hidden)
    let maximumAlpha = stride(from: 3, to: hiddenPixels.count, by: 4).map { hiddenPixels[$0] }.max() ?? 0
    #expect(maximumAlpha == 0)
}
