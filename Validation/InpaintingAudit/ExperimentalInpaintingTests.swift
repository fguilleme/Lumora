import CoreImage
import Foundation
import Testing
@testable import LumoraCore

@Test func inpaintingCropsKeepAspectAndCoverTheRequestedRect() {
    let source = CGRect(x: 35, y: -19, width: 4000, height: 1400)
    let target = CGRect(x: 3760, y: 58, width: 243, height: 120)
    let crop = ExperimentalInpaintingRenderer.window(extent: source, target: target, mode: .adaptive)
    #expect(source.contains(crop))
    #expect(crop.contains(target))
    #expect(crop.width == crop.height)
    let global = ExperimentalInpaintingRenderer.window(extent: source, target: target, mode: .wholePhoto)
    #expect(global.contains(source))
    let wideTarget = CGRect(x: 502, y: 200, width: 2450, height: 220)
    #expect(ExperimentalInpaintingRenderer.window(extent: source, target: wideTarget, mode: .adaptive).contains(wideTarget))
}

@Test func inpaintingShadowRejectsASeparateDarkSurfaceWithDifferentChroma() throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 240, height: 160)
    let area = CGRect(x: 80, y: 61, width: 25, height: 38)
    let selection = CIImage(color: .white).cropped(to: area)
        .composited(over: CIImage(color: .black).cropped(to: extent))
    let input = CIImage(color: CIColor(red: 0.14, green: 0.27, blue: 0.54))
        .cropped(to: CGRect(x: 101, y: 55, width: 45, height: 48))
        .composited(over: CIImage(color: CIColor(red: 0.78, green: 0.68, blue: 0.52)).cropped(to: extent))
    #expect(try InpaintingShadow.propose(in: input, selection: selection, bounds: area, context: context) == nil)
}

@Test(arguments: [1.0, 3.0]) func inpaintingFindsAnAttachedShadowOnAnEvenSurface(blur: Double) throws {
    let context = CIContext()
    let extent = CGRect(x: 0, y: 0, width: 240, height: 160)
    let objectRect = CGRect(x: 80, y: 63, width: 36, height: 44)
    let shadowRect = CGRect(x: 108, y: 58, width: 42, height: 28)
    let selection = CIImage(color: .white).cropped(to: objectRect)
        .composited(over: CIImage(color: .black).cropped(to: extent))
    let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let litColor = try #require(CIColor(red: 0.55, green: 0.49, blue: 0.40, alpha: 1, colorSpace: linear))
    let shadedColor = try #require(CIColor(red: 0.33, green: 0.294, blue: 0.24, alpha: 1, colorSpace: linear))
    let lit = CIImage(color: litColor).cropped(to: extent)
    let shadow = CIImage(color: shadedColor).cropped(to: shadowRect)
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur])
    let object = CIImage(color: .blue).cropped(to: objectRect)
    let input = object.composited(over: shadow.composited(over: lit)).cropped(to: extent)
    let proposal = try #require(try InpaintingShadow.propose(in: input, selection: selection, bounds: objectRect, context: context))
    #expect(proposal.bounds.intersects(shadowRect))
    #expect(!proposal.bounds.contains(CGPoint(x: 51, y: 73)))
    #expect(proposal.confidence >= 0.58)
}
