import CoreImage
import CoreML
import Foundation
import Testing
@testable import LumoraCore

func verifyRestoredRepair(_ repair: ImageRepair, matches patch: Data, and rect: CGRect, scene: String) {
    #expect(repair.patchPNG == patch, "Unexpected reconstruction in \(scene)")
    #expect(repair.patchRect == rect, "Unexpected crop in \(scene)")
    #expect(repair.patchMaskPNG == nil, "Unexpected compositing route in \(scene)")
}

@Test func inpaintingRestorationMatchesReferenceOnSimpleBackground() throws {
    guard ProcessInfo.processInfo.environment["LUMORA_INPAINT_MODEL_PATH"] != nil else { return }
    let context = CIContext(options: [.cacheIntermediates: false])
    let extent = CGRect(x: 0, y: 0, width: 384, height: 256)
    let bounds = CGRect(x: 159, y: 94, width: 68, height: 68)
    let background = CIImage(color: CIColor(red: 0.41, green: 0.61, blue: 0.50)).cropped(to: extent)
    let source = CIImage(color: .red).cropped(to: bounds).composited(over: background)
    let matte = CIImage(color: .white).cropped(to: bounds)
        .composited(over: CIImage(color: .black).cropped(to: extent))
    let bitmap = try #require(context.createCGImage(matte, from: extent))
    let center = MaskPoint(x: 0.5, y: 0.5)
    let selected = try EraserObjectMask.selecting(bitmap, at: center, context: context)
    let objectMask = try #require(selected)
    var correction = ManualBlemishCorrection(targetCenter: center, targetRadius: 0.19, sourceCenter: center)
    correction.generalRepair = true
    for mode in ["Brush", "Object"] {
        correction.objectMask = mode == "Object" ? objectMask : nil
        let (patch, rect) = try BaselineInpaintingRenderer.generate(source, correction: correction, context: context)
        let repair = try InpaintingRenderer.generate(source, correction: correction, context: context)
        verifyRestoredRepair(repair, matches: patch, and: rect, scene: mode)
    }
}

@Test func inpaintingAudit() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["LUMORA_ERASER_CORPUS"] else { return }
    let root = URL(fileURLWithPath: path)
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
    let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
    let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    let gray = try #require(CGColorSpace(name: CGColorSpace.linearGray))
    for folder in folders.sorted(by: { $0.path < $1.path }) {
        let photoURL = folder.appendingPathComponent("input.png")
        guard let input = CIImage(contentsOf: photoURL),
              let object = CIImage(contentsOf: folder.appendingPathComponent("object.png"), options: [.colorSpace: NSNull()])
        else { continue }
        func mask(_ image: CIImage) throws -> EraserObjectMask {
            let data = try #require(context.pngRepresentation(of: image, format: .L8, colorSpace: gray))
            return EraserObjectMask(png: data, bounds: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let point = MaskPoint(x: 0.43, y: 0.5)
        var correction = ManualBlemishCorrection(targetCenter: point, targetRadius: 0.05, sourceCenter: point)
        correction.generalRepair = true
        correction.version = 3
        let bitmap = try #require(context.createCGImage(object, from: object.extent, format: .L8, colorSpace: gray))
        correction.objectMask = try #require(try EraserObjectMask.selecting(bitmap, at: point, context: context))
        func save(_ image: CIImage, _ name: String) throws {
            try context.writePNGRepresentation(of: image, to: folder.appendingPathComponent(name + ".png"),
                                               format: .RGBA8, colorSpace: sRGB)
        }
        func saveRepair(_ repair: ImageRepair, _ name: String) throws {
            try save(try ImageRepairRenderer.apply(input, repairs: [repair]), name)
            guard let data = repair.patchMaskPNG, let rect = repair.patchRect,
                  let matte = CIImage(data: data, options: [.colorSpace: NSNull()]) else { return }
            let placed = matte.transformed(by: .init(scaleX: (rect.width * input.extent.width) / matte.extent.width,
                                                          y: (rect.height * input.extent.height) / matte.extent.height))
                .transformed(by: .init(translationX: rect.minX * input.extent.width, y: rect.minY * input.extent.height))
                .composited(over: CIImage(color: .black).cropped(to: input.extent)).cropped(to: input.extent)
            try context.writePNGRepresentation(of: placed, to: folder.appendingPathComponent(name + "-coverage.png"),
                                               format: .L8, colorSpace: gray)
        }
        let start = ContinuousClock.now
        let (png, rect) = try BaselineInpaintingRenderer.generate(input, correction: correction, context: context)
        try saveRepair(ImageRepair(correction: correction, patchPNG: png, patchRect: rect, usesInpainting: true), "baseline")
        print("MEASURE", folder.lastPathComponent, "baseline", start.duration(to: .now), rect)
        if let prediction = try InpaintingShadow.propose(in: input,
            selection: HealingTargetMask.image(correction, extent: input.extent, hard: true),
            bounds: HealingTargetMask.bounds(correction, extent: input.extent), context: context) {
            try context.writePNGRepresentation(of: prediction.matte, to: folder.appendingPathComponent("shadow-proposed.png"),
                                               format: .L8, colorSpace: gray)
            print("SHADOW", folder.lastPathComponent, prediction.confidence)
        } else {
            try context.writePNGRepresentation(of: CIImage(color: .black).cropped(to: input.extent),
                                               to: folder.appendingPathComponent("shadow-proposed.png"),
                                               format: .L8, colorSpace: gray)
        }
        func exercise(_ name: String, _ options: InpaintingOptions = .init(),
                      source: CIImage? = nil, edited: ManualBlemishCorrection? = nil) throws {
            let start = ContinuousClock.now
            let repair = try ExperimentalInpaintingRenderer.generate(source ?? input, correction: edited ?? correction,
                                                         context: context, options: options)
            try saveRepair(repair, name)
            print("MEASURE", folder.lastPathComponent, name, start.duration(to: .now), String(describing: repair.patchRect))
        }
        try exercise("adaptive")
        try exercise("whole", .init(context: .wholePhoto))
        try exercise("auto-shadow", .init(includeShadows: true))
        try exercise("lama-only", .init(refineColors: false))
        if let shadow = CIImage(contentsOf: folder.appendingPathComponent("shadow.png"), options: [.colorSpace: NSNull()]) {
            let hard = shadow.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.06])
            let complete = object.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: hard])
            let completeBitmap = try #require(context.createCGImage(complete, from: complete.extent, format: .L8, colorSpace: gray))
            var corrected = correction
            corrected.objectMask = try EraserObjectMask.selecting(completeBitmap, at: point, context: context) ?? mask(complete)
            try exercise("complete-mask", edited: corrected)
        }
        if folder.lastPathComponent != "cat-chair" {
            let scale = 512 / max(input.extent.width, input.extent.height)
            let reduced = input.transformed(by: .init(scaleX: scale, y: scale))
            let raster = try #require(context.createCGImage(reduced, from: reduced.extent, format: .RGBA8, colorSpace: sRGB))
            try exercise("source512", source: CIImage(cgImage: raster))
        }
        for radius in [0, 4, 8, 16, 32] {
            try exercise("pad-\(radius)", .init(paddingAt512: CGFloat(radius)))
        }
    }
}

@Test func inpaintingAuditModelGrid() throws {
    guard ProcessInfo.processInfo.environment["LUMORA_ERASER_CORPUS"] != nil else { return }
    let model = try MLModel(contentsOf: InpaintingModelStore.modelURL)
    let photo = try #require(model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint)
    #expect(photo.pixelsWide == 800 && photo.pixelsHigh == 800)
    for size in [256, 512, 768, 1024, 1536] {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, size, size, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        #expect(status == kCVReturnSuccess)
        let provider = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: pixels)])
        do {
            // Validate specifically against the feature constraint, independently of the mask.
            let feature = try #require(provider.featureValue(for: "image"))
            let description = try #require(model.modelDescription.inputDescriptionsByName["image"])
            #expect(!description.isAllowedValue(feature))
        }
    }
}
