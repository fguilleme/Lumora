import CoreImage
import Foundation
import Testing
@testable import LumoraCore

private func pixels(_ image: CIImage, extent: CGRect, context: CIContext) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: Int(extent.width * extent.height) * 4)
    context.render(image, toBitmap: &result, rowBytes: Int(extent.width) * 4,
                   bounds: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    return result
}

@Test func objectEraserSelectsTheTouchedSilhouetteAndPreservesOrientationAndPixels() throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 100, height: 80)
    let first = CGRect(x: 16, y: 48, width: 28, height: 20)
    let occludedPart = CGRect(x: 19, y: 34, width: 10, height: 5)
    let second = CGRect(x: 65, y: 14, width: 15, height: 14)
    let black = CIImage(color: .black).cropped(to: extent)
    let silhouette = CIImage(color: .white).cropped(to: first).composited(over:
        CIImage(color: .white).cropped(to: occludedPart).composited(over: black))
    let photo = CIImage(color: .white).cropped(to: second).composited(over: silhouette)
    let bitmap = try #require(context.createCGImage(silhouette, from: extent))
    #expect(try EraserObjectMask.selecting(bitmap, at: .init(x: 0.5, y: 0.5), context: context) == nil)
    let mask = try #require(try EraserObjectMask.selecting(bitmap, at: .init(x: 0.25, y: 0.25), context: context))
    let selected = mask.rect(in: extent)
    let expected = first.union(occludedPart)
    #expect(abs(selected.minX - expected.minX) < 0.01 && abs(selected.minY - expected.minY) < 0.01)
    #expect(abs(selected.width - expected.width) < 0.01 && abs(selected.height - expected.height) < 0.01)

    var correction = ManualBlemishCorrection(targetCenter: .init(x: 0.25, y: 0.25),
        targetRadius: 0.01, sourceCenter: .init(x: 0.25, y: 0.25))
    correction.generalRepair = true
    correction.objectMask = mask
    #expect(ImageRepair.needsInpainting(correction))
    let fill = CIImage(color: .green).cropped(to: extent)
    let png = try #require(context.pngRepresentation(of: fill, format: .RGBA8,
                                                      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    let repair = ImageRepair(correction: correction, patchPNG: png,
                             patchRect: CGRect(x: 0, y: 0, width: 1, height: 1), usesInpainting: true)
    let decoded = try JSONDecoder().decode(ImageRepair.self, from: JSONEncoder().encode(repair))
    #expect(decoded == repair)
    let result = pixels(try ImageRepairRenderer.apply(photo, repairs: [decoded]), extent: extent, context: context)
    let original = pixels(photo, extent: extent, context: context)
    let objectFarFromTap = (28 * 100 + 42) * 4
    let disconnected = (43 * 100 + 24) * 4
    let otherObject = (60 * 100 + 73) * 4
    #expect(result[objectFarFromTap] < 4 && result[objectFarFromTap + 1] > 250)
    #expect(result[disconnected] < 4 && result[disconnected + 1] > 250)
    #expect(result[otherObject..<otherObject+4] == original[otherObject..<otherObject+4])
}

@Test func eraserRejectsASelectionThatCoversNearlyTheWholePhoto() throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 64, height: 64)
    let bitmap = try #require(context.createCGImage(CIImage(color: .white).cropped(to: extent), from: extent))
    #expect(try EraserObjectMask.selecting(bitmap, at: .init(x: 0.5, y: 0.5), context: context) == nil)
}

@Test func largeObjectFillRestoresDistinctSurfaceColorsWithoutChangingTheSurroundings() throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 384, height: 384)
    let source = CIImage(color: CIColor(red: 0.82, green: 0.05, blue: 0.07)).cropped(to: extent)
    let wood = CIImage(color: CIColor(red: 0.84, green: 0.59, blue: 0.28))
        .cropped(to: CGRect(x: 128, y: 0, width: 128, height: 384))
    let wall = CIImage(color: CIColor(red: 0.13, green: 0.53, blue: 0.79))
        .cropped(to: CGRect(x: 256, y: 0, width: 128, height: 384))
    let background = wall.composited(over: wood.composited(over: source))
    let target = CIImage(color: .white).cropped(to: extent.insetBy(dx: 42, dy: 80))
        .composited(over: CIImage(color: .black).cropped(to: extent))
    let palette = try #require(try InpaintingColorRefinement.palette(from: background, inferenceMask: target, context: context))
    let fill = background.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.6])
    let refined = InpaintingColorRefinement.apply(to: fill, target: target, palette: palette)
    let original = pixels(background, extent: extent, context: context)
    let before = pixels(fill, extent: extent, context: context)
    let after = pixels(refined, extent: extent, context: context)
    for column in [88, 192, 296] {
        let index = (192 * 384 + column) * 4
        let baseline = (index..<index + 3).reduce(0) { $0 + abs(Int(before[$1]) - Int(original[$1])) }
        let refinedError = (index..<index + 3).reduce(0) { $0 + abs(Int(after[$1]) - Int(original[$1])) }
        #expect(refinedError < baseline)
    }
    #expect(after.prefix(384 * 4) == before.prefix(384 * 4))
    #expect(try InpaintingColorRefinement.palette(from: source, inferenceMask: target, context: context) == nil)
}

@Test func objectEraserAcceptsAConnectedCompletionButKeepsPreciseSelections() throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 160, height: 128)
    let tap = MaskPoint(x: 0.45, y: 0.60)
    let body = CGRect(x: 41, y: 25, width: 60, height: 55)
    let contents = CGRect(x: 45, y: 78, width: 50, height: 24)
    let unrelated = CGRect(x: 105, y: 40, width: 25, height: 32)
    func mask(_ parts: [CGRect]) throws -> EraserObjectMask {
        let photo = parts.reduce(CIImage(color: .black).cropped(to: extent)) { image, rect in
            CIImage(color: .white).cropped(to: rect).composited(over: image)
        }
        let bitmap = try #require(context.createCGImage(photo, from: extent))
        let selection = try EraserObjectMask.selecting(bitmap, at: tap, context: context)
        return try #require(selection)
    }
    let bodyMask = try mask([body])
    let complete = try mask([body, contents])
    let detached = try mask([body, unrelated])
    let small = try mask([CGRect(x: 65, y: 44, width: 16, height: 16)])
    let shifted = try mask([CGRect(x: 55, y: 30, width: 61, height: 70)])
    #expect(try complete.completes(bodyMask, imageSize: extent.size, context: context))
    #expect(try !complete.completes(small, imageSize: extent.size, context: context))
    #expect(try !detached.completes(bodyMask, imageSize: extent.size, context: context))
    #expect(try !shifted.completes(bodyMask, imageSize: extent.size, context: context))
    #expect(try !bodyMask.completes(bodyMask, imageSize: extent.size, context: context))
}
