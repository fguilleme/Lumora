import CoreImage
import Foundation
import Testing
@testable import LumoraCore

@Test func inpaintingAuditPhotos() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["LUMORA_ERASER_PHOTOS"] else { return }
    let root = URL(fileURLWithPath: path)
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
    let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
    let detector = EraserObjectDetector()
    for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
        guard let input = CIImage(contentsOf: folder.appendingPathComponent("input.jpg"),
                                  options: [.applyOrientationProperty: true]) else { continue }
        let point = MaskPoint(x: 0.52, y: 0.54)
        let factor = min(1, 1024 / max(input.extent.width, input.extent.height))
        let scaled = input.transformed(by: .init(scaleX: factor, y: factor))
        let bitmap = try #require(context.createCGImage(scaled, from: scaled.extent, format: .RGBA8, colorSpace: sRGB))
        let diagnostics = try #require(InpaintingDiagnostics())
        diagnostics.image("00-original", input, context: context)
        let start = ContinuousClock.now
        let object = try await #require(detector.detect(at: point, in: bitmap, diagnostics: diagnostics))
        diagnostics.phase("segmentation", since: start)
        let segmentation = try object.binaryImage(in: input.extent)
        try context.writePNGRepresentation(of: segmentation, to: folder.appendingPathComponent("object.png"),
                                           format: .L8, colorSpace: gray)
        var correction = ManualBlemishCorrection(targetCenter: point, targetRadius: 0.01, sourceCenter: point)
        correction.generalRepair = true
        correction.version = 3
        correction.objectMask = object
        func save(_ repair: ImageRepair, _ name: String) throws {
            let image = try ImageRepairRenderer.apply(input, repairs: [repair])
            try context.writePNGRepresentation(of: image, to: folder.appendingPathComponent(name + ".png"),
                                               format: .RGBA8, colorSpace: sRGB)
            print("PHOTO", folder.lastPathComponent, name, String(describing: repair.patchRect))
        }
        try save(ExperimentalInpaintingRenderer.generate(input, correction: correction, context: context,
                                             options: .init(includeShadows: true), diagnostics: diagnostics), "auto-shadow")
        let report = try #require(diagnostics.finish())
        let destination = folder.appendingPathComponent("diagnostics")
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: report, to: destination)
        let (png, rect) = try BaselineInpaintingRenderer.generate(input, correction: correction, context: context)
        let restored = try InpaintingRenderer.generate(input, correction: correction, context: context)
        verifyRestoredRepair(restored, matches: png, and: rect, scene: folder.lastPathComponent)
        try save(restored, "baseline")
        try save(ExperimentalInpaintingRenderer.generate(input, correction: correction, context: context), "adaptive")
        try save(ExperimentalInpaintingRenderer.generate(input, correction: correction, context: context, options: .init(context: .wholePhoto)), "whole")
        try save(ExperimentalInpaintingRenderer.generate(input, correction: correction, context: context, options: .init(refineColors: false)), "lama-only")
        if let shadow = CIImage(contentsOf: folder.appendingPathComponent("manual-shadow.png"), options: [.colorSpace: NSNull()]) {
            let target = segmentation.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: shadow])
            let matte = try #require(context.createCGImage(target, from: input.extent, format: .L8, colorSpace: gray))
            correction.objectMask = try #require(try EraserObjectMask.selecting(matte, at: point, context: context))
            try save(ExperimentalInpaintingRenderer.generate(input, correction: correction, context: context), "complete-mask")
            try save(InpaintingRenderer.generate(input, correction: correction, context: context), "restored-complete-mask")
        }
    }
}
