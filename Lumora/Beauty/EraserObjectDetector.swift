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

    func detect(at point: MaskPoint, in image: CGImage) async throws -> EraserObjectMask? {
        try Task.checkCancellation()
        let seed = NormalizedPoint(x: point.x, y: 1 - point.y)
        let handler = ImageRequestHandler(image, orientation: .up)
        #if !targetEnvironment(simulator)
        if #available(iOS 27.0, macOS 27.0, *) {
            do {
                let request = GenerateIterativeSegmentationRequest(seedPoint: seed)
                if await request.assetStatus != .ready { try await request.downloadAssets() }
                try Task.checkCancellation()
                if let result = try await handler.perform(request),
                   let mask = try EraserObjectMask.selecting(result.cgImage, at: point, context: context) {
                    return mask
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Older hardware or unavailable model assets can still use subject lifting.
                try Task.checkCancellation()
            }
        }
        #endif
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
        return try EraserObjectMask.selecting(bitmap, at: point, context: context)
    }
}
