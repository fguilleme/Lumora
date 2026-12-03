import CoreGraphics
import Vision

@available(iOS 27.0, macOS 27.0, *)
enum VisionPointSegmentation {
    static func mask(
        in image: CGImage,
        seed: CGPoint,
        refinements: [MagicSelectionPoint] = []
    ) async throws -> CGImage? {
        try Task.checkCancellation()
        let request = GenerateIterativeSegmentationRequest(seedPoint: normalized(seed))
        for refinement in refinements {
            let point = normalized(refinement.location)
            if refinement.includes {
                try request.addIncludedPoint(point)
            } else {
                try request.addExcludedPoint(point)
            }
        }
        if await request.assetStatus != .ready {
            try await request.downloadAssets()
        }
        try Task.checkCancellation()
        let handler = ImageRequestHandler(image, orientation: .up)
        let result = try await handler.perform(request)
        try Task.checkCancellation()
        return try result?.cgImage
    }

    private static func normalized(_ point: CGPoint) -> NormalizedPoint {
        NormalizedPoint(x: point.x, y: 1 - point.y)
    }
}
