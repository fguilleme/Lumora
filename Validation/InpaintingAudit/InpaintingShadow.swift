import CoreImage
import Foundation
import simd
@testable import LumoraCore

/// A cast-shadow proposal from visible pixels in the original, uncropped photo.
/// The user opts in because matching chromaticity alone cannot distinguish a
/// shadow from a different surface with the same color.
enum InpaintingShadow {
    struct Proposal {
        let matte: CIImage
        let bounds: CGRect
        let confidence: Double
    }

    static func propose(in input: CIImage, selection: CIImage, bounds: CGRect, context: CIContext,
                        diagnostics: InpaintingDiagnostics? = nil) throws -> Proposal? {
        let extent = input.extent
        let factor = min(1, 320 / max(extent.width, extent.height))
        let width = Int((extent.width * factor).rounded()), height = Int((extent.height * factor).rounded())
        guard width >= 24, height >= 24, max(bounds.width, bounds.height) * factor >= 12 else { return nil }
        let count = width * height
        let raster = CGRect(x: 0, y: 0, width: width, height: height)
        let sx = CGFloat(width) / extent.width, sy = CGFloat(height) / extent.height
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(.init(scaleX: sx, y: sy))
        var mask = [UInt8](repeating: 0, count: count)
        context.render(selection.transformed(by: transform), toBitmap: &mask, rowBytes: width,
                       bounds: raster, format: .L8, colorSpace: nil)
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let reduced = input.transformed(by: transform).clampedToExtent()
        var rgba = [Float](repeating: 0, count: count * 4)
        var smooth = rgba
        context.render(reduced, toBitmap: &rgba, rowBytes: width * 16, bounds: raster, format: .RGBAf, colorSpace: linear)
        context.render(reduced.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.8]),
                       toBitmap: &smooth, rowBytes: width * 16, bounds: raster, format: .RGBAf, colorSpace: linear)
        let luma = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let features = (0..<count).map { index -> Feature in
            let i = index * 4
            let color = simd_max(.zero, SIMD3(smooth[i], smooth[i + 1], smooth[i + 2]))
            let brightness = simd_dot(color, luma)
            let fine = simd_dot(SIMD3(rgba[i], rgba[i + 1], rgba[i + 2]), luma)
            return Feature(y: brightness, chroma: color / max(0.06, color.sum()),
                           texture: abs(fine - brightness) / max(0.06, brightness))
        }

        let maximumReach = min(76, max(12, Int(max(bounds.width, bounds.height) * factor * 0.72)))
        let distances = distances(from: mask, width: width, height: height, limit: maximumReach)
        let objectArea = mask.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        guard objectArea >= 30 else { return nil }
        // Contrast in a highly textured neighborhood repeatedly matched other
        // materials in the photo trials. Leave those areas to the brush.
        var neighborhoodCount = 0, texturedCount = 0
        for i in distances.indices where (3...28).contains(distances[i]) {
            neighborhoodCount += 1
            if features[i].texture > 0.20 { texturedCount += 1 }
        }
        let textureFraction = Double(texturedCount) / Double(max(1, neighborhoodCount))
        diagnostics?.measure("shadowNeighborhoodTextureFraction", textureFraction)
        guard neighborhoodCount >= 32, textureFraction <= 0.19 else {
            diagnostics?.detail("shadowDecision", "Need a manual mask in this textured neighborhood")
            return nil
        }
        let directions = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)]
        let offsets = [5, 11, 20, 32].flatMap { radius in
            directions.map { (radius * $0.0, radius * $0.1) }
        }
        var evidence = [Float](repeating: 0, count: count)
        for y in 0..<height {
            try Task.checkCancellation()
            for x in 0..<width {
                let i = y * width + x
                guard (1...maximumReach).contains(Int(distances[i])), features[i].y > 0.035 else { continue }
                let target = features[i]
                var matching = 0
                var best: Float = 0
                for (dx, dy) in offsets {
                    let xx = x + dx, yy = y + dy
                    guard (0..<width).contains(xx), (0..<height).contains(yy) else { continue }
                    let j = yy * width + xx
                    guard distances[j] >= 4 else { continue }
                    let lit = features[j]
                    let ratio = target.y / max(0.03, lit.y)
                    guard (0.32...0.89).contains(ratio), lit.y - target.y >= 0.042 else { continue }
                    let chromaError = simd_distance(lit.chroma, target.chroma)
                    guard chromaError < 0.042, abs(lit.texture - target.texture) < 0.13 else { continue }
                    matching += 1
                    let contrast = min(1, (1 - ratio) / 0.27)
                    best = max(best, contrast * (1 - chromaError / 0.075))
                }
                if matching >= 2 { evidence[i] = best }
            }
        }

        // The color blur can contaminate the first few samples at the object's
        // edge. Allow the contact to start just beyond that transition.
        let contactReach: UInt8 = 5
        var chosen: [Int] = []
        var chosenConfidence: Double = 0
        var seen = [Bool](repeating: false, count: count)
        for seed in 0..<count where distances[seed] <= contactReach && evidence[seed] >= 0.60 && !seen[seed] {
            var component = [seed]
            seen[seed] = true
            var cursor = 0, strength: Float = 0, contact = 0
            while cursor < component.count {
                if cursor.isMultiple(of: 512) { try Task.checkCancellation() }
                let i = component[cursor]
                cursor += 1
                strength += evidence[i]
                if distances[i] <= contactReach { contact += 1 }
                visitNeighbors(of: i, width: width, height: height) { j in
                    if !seen[j], evidence[j] >= 0.37 { seen[j] = true; component.append(j) }
                }
            }
            let confidence = Double(strength) / Double(component.count)
            guard component.count >= max(18, objectArea / 80), component.count <= objectArea * 2,
                  contact >= 5, confidence >= 0.58 else { continue }
            if Double(component.count) * confidence > Double(chosen.count) * chosenConfidence {
                chosen = component; chosenConfidence = confidence
            }
        }
        guard !chosen.isEmpty else {
            diagnostics?.detail("shadowDecision", "No connected shadow with sufficient confidence")
            return nil
        }
        var rasterMask = [UInt8](repeating: 0, count: count)
        var left = width, right = 0, top = height, bottom = 0
        for i in chosen {
            rasterMask[i] = 255
            let x = i % width, row = i / width
            left = min(left, x); right = max(right, x); top = min(top, row); bottom = max(bottom, row)
        }
        let bitmap = CIImage(bitmapData: Data(rasterMask), bytesPerRow: width, size: raster.size,
                             format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
        let box = CGRect(x: left, y: height - bottom - 1, width: right - left + 1, height: bottom - top + 1)
        let restore = transform.inverted()
        return Proposal(matte: bitmap.transformed(by: restore).cropped(to: extent), bounds: box.applying(restore),
                        confidence: chosenConfidence)
    }

    private struct Feature {
        let y: Float
        let chroma: SIMD3<Float>
        let texture: Float
    }

    private static func distances(from mask: [UInt8], width: Int, height: Int, limit: Int) -> [UInt8] {
        var distance = [UInt8](repeating: .max, count: mask.count)
        var queue: [Int] = []
        for i in mask.indices where mask[i] >= 128 { distance[i] = 0; queue.append(i) }
        var cursor = 0
        while cursor < queue.count {
            let i = queue[cursor]
            cursor += 1
            let next = distance[i] + 1
            if next > limit { continue }
            visitNeighbors(of: i, width: width, height: height) { j in
                if distance[j] == .max { distance[j] = next; queue.append(j) }
            }
        }
        return distance
    }

    private static func visitNeighbors(of i: Int, width: Int, height: Int, _ visit: (Int) -> Void) {
        if i % width > 0 { visit(i - 1) }
        if i % width + 1 < width { visit(i + 1) }
        if i >= width { visit(i - width) }
        if i + width < width * height { visit(i + width) }
    }
}
