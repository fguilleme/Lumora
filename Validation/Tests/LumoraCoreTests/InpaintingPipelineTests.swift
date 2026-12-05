import CoreImage
import Foundation
import Testing
@testable import LumoraCore

@Test func inpaintingPreservesWideGamutPixelsAndAlphaOutsideCoverage() throws {
    let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
    let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
    let context = CIContext(options: [.workingColorSpace: space])
    let rect = CGRect(x: 0, y: 0, width: 32, height: 16)
    let source = CIImage(color: CIColor(red: 0.19, green: 0.78, blue: 0.05, alpha: 0.45, colorSpace: space)!).cropped(to: rect)
    let patch = CIImage(color: .red).cropped(to: rect)
    let coverageRect = CGRect(x: 10, y: 3, width: 8, height: 8)
    let coverage = CIImage(color: .white).cropped(to: coverageRect)
        .composited(over: CIImage(color: .black).cropped(to: rect))
    let point = MaskPoint(x: 0.5, y: 0.5)
    let correction = ManualBlemishCorrection(targetCenter: point, targetRadius: 0.12, sourceCenter: point)
    let repair = ImageRepair(correction: correction,
        patchPNG: try #require(context.pngRepresentation(of: patch, format: .RGBA8, colorSpace: space)),
        patchRect: CGRect(x: 0, y: 0, width: 1, height: 1),
        patchMaskPNG: try #require(context.pngRepresentation(of: coverage, format: .L8, colorSpace: gray)),
        usesInpainting: true)
    let reopened = try JSONDecoder().decode(ImageRepair.self, from: JSONEncoder().encode(repair))
    let output = try ImageRepairRenderer.apply(source, repairs: [reopened])
    func sample(_ image: CIImage, at x: Int) -> [Float] {
        var pixel = [Float](repeating: 0, count: 4)
        context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: x, y: 7, width: 1, height: 1),
                       format: .RGBAf, colorSpace: space)
        return pixel
    }
    #expect(sample(source, at: 5) == sample(output, at: 5))
    #expect(abs(sample(source, at: 14)[3] - sample(output, at: 14)[3]) < 0.0001)
    #expect(sample(output, at: 14)[0] > sample(source, at: 14)[0])
}

@Test func inpaintingObjectMaskRetainsAnOpeningAndAcceptsBrushCorrections() throws {
    let context = CIContext()
    let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
    let extent = CGRect(x: 0, y: 0, width: 128, height: 96)
    let object = CGRect(x: 30, y: 25, width: 50, height: 47)
    let opening = CGRect(x: 48, y: 41, width: 13, height: 15)
    let solid = CIImage(color: .white).cropped(to: object)
    let shape = CIImage(color: .black).cropped(to: opening).composited(over: solid)
        .composited(over: CIImage(color: .black).cropped(to: extent))
    let bitmap = try #require(context.createCGImage(shape, from: extent, format: .L8, colorSpace: gray))
    let selection = MaskPoint(x: 0.30, y: 0.5)
    let instance = try #require(try EraserObjectMask.selecting(bitmap, at: selection, context: context))
    var correction = ManualBlemishCorrection(targetCenter: selection, targetRadius: 0.04, sourceCenter: selection)
    correction.objectMask = instance
    correction.targetStrokes = [
        .init(points: [.init(x: 0.70, y: 0.5)], radius: 0.05, erase: false),
        .init(points: [selection], radius: 0.035, erase: true)
    ]
    let mask = try HealingTargetMask.image(correction, extent: extent, hard: true)
    let exclusions = try HealingTargetMask.image(correction, extent: extent, hard: true, exclusions: true)
    func sample(_ image: CIImage, x: Int, y: Int) -> UInt8 {
        var value: UInt8 = 0
        context.render(image, toBitmap: &value, rowBytes: 1, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                       format: .L8, colorSpace: nil)
        return value
    }
    #expect(sample(mask, x: 54, y: 48) == 0)
    #expect(sample(mask, x: 72, y: 48) == 255)
    #expect(sample(mask, x: 90, y: 48) == 255)
    #expect(sample(mask, x: 38, y: 48) == 0)
    #expect(sample(exclusions, x: 38, y: 48) == 255)
}

@Test(arguments: [false, true]) func eraserExposureBalancesOnlyTheRepair(usesInpainting: Bool) throws {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let context = CIContext(options: [.workingColorSpace: colorSpace])
    let extent = CGRect(x: 0, y: 0, width: 128, height: 96)
    let target = MaskPoint(x: 0.27, y: 0.5)
    let donor = MaskPoint(x: 0.73, y: 0.5)
    func gray(_ value: CGFloat, in rect: CGRect) throws -> CIImage {
        let color = try #require(CIColor(red: value, green: value, blue: value, alpha: 1, colorSpace: colorSpace))
        return CIImage(color: color).cropped(to: rect)
    }
    let background = try gray(0.32, in: extent)
    let darkObject = try gray(0.03, in: CGRect(x: 28, y: 42, width: 13, height: 12))
    let darkSource = try gray(0.16, in: CGRect(x: 89, y: 43, width: 10, height: 10))
    let input = darkSource.composited(over: darkObject.composited(over: background))
    var correction = ManualBlemishCorrection(targetCenter: target, targetRadius: 0.07, sourceCenter: donor)
    correction.generalRepair = true
    correction.version = 3
    var repair = ImageRepair(correction: correction)
    if usesInpainting {
        let patch = try gray(0.16, in: extent)
        repair.patchPNG = try #require(context.pngRepresentation(of: patch, format: .RGBA8, colorSpace: colorSpace))
        repair.patchRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        repair.usesInpainting = true
    }
    func samples(_ image: CIImage, x: Int) -> [Float] {
        var rgba = [Float](repeating: 0, count: 4)
        context.render(image, toBitmap: &rgba, rowBytes: 16,
                       bounds: CGRect(x: x, y: 48, width: 1, height: 1), format: .RGBAf, colorSpace: colorSpace)
        return rgba
    }
    let before = try ImageRepairRenderer.apply(input, repairs: [repair])
    repair.correction.repairExposure = 1
    let restored = try JSONDecoder().decode(ImageRepair.self, from: JSONEncoder().encode(repair))
    let after = try ImageRepairRenderer.apply(input, repairs: [restored])
    let expected = samples(background, x: 34)[0]
    #expect(abs(samples(after, x: 34)[0] - expected) < 0.012)
    #expect(abs(samples(after, x: 34)[0] - expected) < abs(samples(before, x: 34)[0] - expected))
    #expect(samples(before, x: 10) == samples(after, x: 10))
    #expect(samples(before, x: 93) == samples(after, x: 93))
    #expect(restored == repair)
}
