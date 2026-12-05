import CoreImage
import Foundation
import simd

/// Recovers color separation in a fill when the visible surroundings contain
/// a few distinct surfaces. The model still supplies shape and fine detail.
enum InpaintingColorRefinement {
    private static let analysisSize = 256
    private static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let distanceWeights = SIMD3<Float>(0.85, 1, 1)

    static func palette(from source: CIImage, inferenceMask: CIImage, context: CIContext) throws -> [SIMD3<Float>]? {
        let extent = source.extent
        let scale = CGAffineTransform(scaleX: CGFloat(analysisSize) / extent.width,
                                      y: CGFloat(analysisSize) / extent.height)
        let analysis = CGRect(x: 0, y: 0, width: analysisSize, height: analysisSize)
        let excluded = inferenceMask.transformed(by: scale)
        let neighborhood = excluded.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 11])
        var coverage = [UInt8](repeating: 0, count: analysisSize * analysisSize)
        var hole = coverage
        context.render(neighborhood, toBitmap: &coverage, rowBytes: analysisSize, bounds: analysis,
                       format: .L8, colorSpace: nil)
        context.render(excluded, toBitmap: &hole, rowBytes: analysisSize, bounds: analysis,
                       format: .L8, colorSpace: nil)
        var pixels = [Float](repeating: 0, count: coverage.count * 4)
        let colors = source.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5])
            .transformed(by: scale).cropped(to: analysis)
        context.render(colors, toBitmap: &pixels, rowBytes: analysisSize * 16, bounds: analysis,
                       format: .RGBAf, colorSpace: linearSRGB)
        let samples = coverage.indices.compactMap { index -> SIMD3<Float>? in
            guard coverage[index] >= 240, hole[index] <= 5 else { return nil }
            let offset = index * 4
            return lab(SIMD3(pixels[offset], pixels[offset + 1], pixels[offset + 2]))
        }
        try Task.checkCancellation()
        return distinctPalette(samples)
    }

    static func apply(to fill: CIImage, target: CIImage, palette: [SIMD3<Float>]) -> CIImage {
        guard let kernel else { return fill }
        let extent = fill.extent
        let interior = target.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5])
            .clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 13])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 8])
        let smooth = fill.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5.5])
        let centers = palette.map { CIVector(x: CGFloat($0.x), y: CGFloat($0.y), z: CGFloat($0.z)) }
        return kernel.apply(extent: extent, arguments: [fill, smooth, interior, centers[0], centers[1], centers[2]]) ?? fill
    }

    private static func distinctPalette(_ samples: [SIMD3<Float>]) -> [SIMD3<Float>]? {
        guard samples.count >= 96 else { return nil }
        let mean = samples.reduce(.zero, +) / Float(samples.count)
        var centers = [mean]
        while centers.count < 3 {
            // Seed away from existing centers without selecting isolated outliers.
            let ordered = samples.map { sample in
                (sample, centers.map { squaredDistance(sample, $0) }.min()!)
            }.sorted { $0.1 < $1.1 }
            centers.append(ordered[ordered.count * 19 / 20].0)
        }
        var counts = [0, 0, 0]
        var errors: [Float] = [0, 0, 0]
        for _ in 0..<18 {
            counts = [0, 0, 0]
            errors = [0, 0, 0]
            var totals = [SIMD3<Float>](repeating: .zero, count: 3)
            for sample in samples {
                let a = squaredDistance(sample, centers[0])
                let b = squaredDistance(sample, centers[1])
                let c = squaredDistance(sample, centers[2])
                let index = a <= b && a <= c ? 0 : (b <= c ? 1 : 2)
                counts[index] += 1
                errors[index] += min(a, min(b, c))
                totals[index] += sample
            }
            guard counts.allSatisfy({ $0 > 0 }) else { return nil }
            centers = totals.indices.map { totals[$0] / Float(counts[$0]) }
        }
        // A gradient can also be clustered mathematically. Only use compact,
        // well separated colors that each have visible support in the photo.
        guard centers.indices.allSatisfy({ index in
            counts[index] * 100 >= samples.count * 8 && errors[index] <= 12 * 12 * Float(counts[index])
        }), squaredDistance(centers[0], centers[1]) >= 24 * 24,
            squaredDistance(centers[0], centers[2]) >= 24 * 24,
            squaredDistance(centers[1], centers[2]) >= 24 * 24 else { return nil }
        let chroma = centers.map { SIMD2($0.y, $0.z) }
        guard max(simd_distance(chroma[0], chroma[1]), simd_distance(chroma[0], chroma[2]),
                  simd_distance(chroma[1], chroma[2])) >= 32 else { return nil }
        return centers
    }

    private static func squaredDistance(_ lhs: SIMD3<Float>, _ rhs: SIMD3<Float>) -> Float {
        simd_length_squared((lhs - rhs) * distanceWeights)
    }

    private static func lab(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        func curve(_ value: Float) -> Float {
            value > 0.008856 ? cbrtf(value) : 7.787 * value + 16.0 / 116.0
        }
        let x = curve(simd_dot(rgb, SIMD3(0.4124564, 0.3575761, 0.1804375)) / 0.95047)
        let y = curve(simd_dot(rgb, SIMD3(0.2126729, 0.7151522, 0.0721750)))
        let z = curve(simd_dot(rgb, SIMD3(0.0193339, 0.1191920, 0.9503041)) / 1.08883)
        return SIMD3(116 * y - 16, 500 * (x - y), 200 * (y - z))
    }

    private static let kernel = CreativeMetal.compile("""
    float labCurve(float v) { return v > 0.008856f ? pow(v, 1.0f / 3.0f) : 7.787f * v + 16.0f / 116.0f; }
    float inverseLabCurve(float v) {
        float cube = v * v * v;
        return cube > 0.008856f ? cube : (v - 16.0f / 116.0f) / 7.787f;
    }
    float3 inpaintLab(float3 rgb) {
        float x = labCurve(dot(rgb, float3(0.4124564f, 0.3575761f, 0.1804375f)) / 0.95047f);
        float y = labCurve(dot(rgb, float3(0.2126729f, 0.7151522f, 0.0721750f)));
        float z = labCurve(dot(rgb, float3(0.0193339f, 0.1191920f, 0.9503041f)) / 1.08883f);
        return float3(116.0f * y - 16.0f, 500.0f * (x - y), 200.0f * (y - z));
    }
    float3 inpaintRGB(float3 lab) {
        float y = (lab.x + 16.0f) / 116.0f;
        float3 xyz = float3(0.95047f * inverseLabCurve(y + lab.y / 500.0f),
                            inverseLabCurve(y), 1.08883f * inverseLabCurve(y - lab.z / 200.0f));
        return clamp(float3(dot(xyz, float3(3.2404542f, -1.5371385f, -0.4985314f)),
                            dot(xyz, float3(-0.9692660f, 1.8760108f, 0.0415560f)),
                            dot(xyz, float3(0.0556434f, -0.2040259f, 1.0572252f))), 0.0f, 1.0f);
    }
    [[ stitchable ]] float4 restoreInpaintColors(coreimage::sample_t fill, coreimage::sample_t smooth,
        coreimage::sample_t interior, float3 a, float3 b, float3 c) {
        float amount = interior.r * 0.68f;
        if (amount < 0.002f) return fill;
        float3 low = inpaintLab(smooth.rgb);
        float3 metric = float3(0.85f, 1.0f, 1.0f);
        float3 distances = float3(length((low - a) * metric), length((low - b) * metric),
                                  length((low - c) * metric));
        float nearest = min(distances.x, min(distances.y, distances.z));
        float3 weights = exp2(-(distances - nearest) / 2.5f);
        float3 goal = (a * weights.x + b * weights.y + c * weights.z) / (weights.x + weights.y + weights.z);
        float3 adjustment = (goal - low) * float3(0.8f, 1.0f, 1.0f);
        return float4(inpaintRGB(inpaintLab(fill.rgb) + adjustment * amount), fill.a);
    }
    """)
}
