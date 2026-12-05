import CoreImage
import Foundation
import Vision

/// Dedicated eraser entry point. Returns a matte in the orientation-applied,
/// uncropped image used by the repair renderer.
@available(macOS 15.0, *)
actor EraserObjectDetector {
    enum Failure: LocalizedError {
        case unavailable

        var errorDescription: String? {
            String(localized: "Object selection is unavailable. Use Brush to mark the area.")
        }
    }

    private let context = CIContext(options: [.cacheIntermediates: false])

    private struct Detection {
        let mask: EraserObjectMask
        let raw: CIImage
        let backend: String
    }

    func detect(at point: MaskPoint, in image: CGImage, diagnostics: InpaintingDiagnostics? = nil) async throws -> EraserObjectMask? {
        try Task.checkCancellation()
        var precise: Detection?
        #if !targetEnvironment(simulator)
        if #available(iOS 27.0, macOS 27.0, *) {
            do {
                if let bitmap = try await VisionPointSegmentation.mask(
                    in: image, seed: CGPoint(x: point.x, y: point.y)),
                   let mask = try EraserObjectMask.selecting(bitmap, at: point, context: context) {
                    precise = Detection(mask: mask, raw: CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()]),
                                        backend: "Vision iterative segmentation")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Older hardware or unavailable model assets can still use subject lifting.
                try Task.checkCancellation()
            }
        }
        #endif
        if let precise, precise.mask.bounds.width * precise.mask.bounds.height < 0.006 {
            return record(precise, diagnostics: diagnostics)
        }

        let foreground: Detection?
        do {
            foreground = try await foregroundInstance(at: point, in: image)
        } catch {
            try Task.checkCancellation()
            if let precise { return record(precise, diagnostics: diagnostics) }
            throw error
        }
        try Task.checkCancellation()
        if let precise, let foreground {
            let size = CGSize(width: image.width, height: image.height)
            if (try? foreground.mask.completes(precise.mask, imageSize: size, context: context)) == true {
                diagnostics?.image("02a-vision-iterative", precise.raw, context: context, mask: true)
                return record(foreground, diagnostics: diagnostics)
            }
        }
        return (precise ?? foreground).map { record($0, diagnostics: diagnostics) }
    }

    private func foregroundInstance(at point: MaskPoint, in image: CGImage) async throws -> Detection? {
        let seed = NormalizedPoint(x: point.x, y: 1 - point.y)
        let handler = ImageRequestHandler(image, orientation: .up)
        let observation: InstanceMaskObservation?
        do {
            observation = try await handler.perform(GenerateForegroundInstanceMaskRequest())
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
        guard let observation else { return nil }
        let instances = observation.instanceAtPoint(seed).intersection(observation.allInstances)
        guard let instance = instances.first else { return nil }
        let buffer = try observation.generateMask(for: IndexSet(integer: instance))
        let bitmap = try InstanceMaskRasterizer.scaledImage(from: buffer, width: image.width, height: image.height)
        guard let mask = try EraserObjectMask.selecting(bitmap, at: point, context: context) else { return nil }
        return Detection(mask: mask, raw: CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]),
                         backend: "Vision foreground instance")
    }

    private func record(_ detection: Detection, diagnostics: InpaintingDiagnostics?) -> EraserObjectMask {
        diagnostics?.detail("segmentation", detection.backend)
        diagnostics?.image("02-vision-raw", detection.raw, context: context, mask: true)
        return detection.mask
    }
}
