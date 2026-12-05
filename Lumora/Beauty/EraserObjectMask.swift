import CoreImage
import Foundation

/// A cropped, binary matte. Bounds use the canonical photo's bottom-left coordinates.
struct EraserObjectMask: Codable, Equatable, Sendable {
    let png: Data
    let bounds: CGRect

    func rect(in extent: CGRect) -> CGRect {
        CGRect(x: extent.minX + bounds.minX * extent.width,
               y: extent.minY + bounds.minY * extent.height,
               width: bounds.width * extent.width, height: bounds.height * extent.height)
    }

    func image(in extent: CGRect, feather: Double) throws -> CIImage {
        let core = try binaryImage(in: extent)
        let margin = Self.edgeMargin(in: extent, feather: feather)
        let extended = core.clampedToExtent()
        let halo = extended.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: margin])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: margin * 0.5])
        return halo.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: core])
            .cropped(to: extent)
    }

    func binaryImage(in extent: CGRect) throws -> CIImage {
        let destination = rect(in: extent)
        guard destination.width > 0, destination.height > 0,
              let bitmap = CIImage(data: png, options: [.colorSpace: NSNull()]) else { throw PhotoError.renderFailed }
        let placed = bitmap.transformed(by: .init(scaleX: destination.width / bitmap.extent.width,
                                                  y: destination.height / bitmap.extent.height))
            .transformed(by: .init(translationX: destination.minX, y: destination.minY))
            .composited(over: CIImage(color: .black).cropped(to: extent))
        return placed.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.5]).cropped(to: extent)
    }

    static func edgeMargin(in extent: CGRect, feather: Double) -> Double {
        max(1, min(extent.width, extent.height) * 0.006 * feather)
    }

    /// Accept a larger Vision instance only when it completes the same silhouette.
    func completes(_ selection: Self, imageSize: CGSize, context: CIContext) throws -> Bool {
        guard imageSize.width > 0, imageSize.height > 0,
              bounds.width <= selection.bounds.width * 1.65,
              bounds.height <= selection.bounds.height * 1.65 else { return false }
        let scale = min(1, 160 / max(imageSize.width, imageSize.height))
        let width = max(1, Int((imageSize.width * scale).rounded()))
        let height = max(1, Int((imageSize.height * scale).rounded()))
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        func rasterize(_ mask: Self) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: width * height)
            let image = try mask.binaryImage(in: extent)
            context.render(image, toBitmap: &pixels, rowBytes: width, bounds: extent, format: .L8, colorSpace: nil)
            return pixels
        }

        let selected = try rasterize(selection)
        var foreground = try rasterize(self)
        var connected: [Int] = []
        var selectedCount = 0
        var foregroundCount = 0
        for index in selected.indices {
            let isSelected = selected[index] >= 128
            let isForeground = foreground[index] >= 128
            if isSelected { selectedCount += 1 }
            if isForeground { foregroundCount += 1 }
            if isSelected && isForeground {
                connected.append(index)
                foreground[index] = 0
            }
        }
        let overlap = connected.count
        // A small explicit selection keeps priority over a much larger instance.
        guard selectedCount > 0,
              selectedCount * 100 >= foregroundCount * 58,
              selectedCount * 100 <= foregroundCount * 90,
              overlap * 100 >= selectedCount * 96 else { return false }

        var next = 0
        while next < connected.count {
            let index = connected[next]
            next += 1
            let x = index % width
            let y = index / width
            for row in max(0, y - 1)...min(height - 1, y + 1) {
                for column in max(0, x - 1)...min(width - 1, x + 1) {
                    let neighbor = row * width + column
                    if foreground[neighbor] >= 128 {
                        foreground[neighbor] = 0
                        connected.append(neighbor)
                    }
                }
            }
        }
        return (connected.count - overlap) * 100 >= (foregroundCount - overlap) * 90
    }

    /// Validate Vision's selected instance against the tap. Keep disconnected
    /// parts of that instance, such as a leg partly hidden behind a railing.
    static func selecting(_ bitmap: CGImage, at point: MaskPoint, context: CIContext) throws -> Self? {
        let width = bitmap.width, height = bitmap.height
        guard (1...2048).contains(width), (1...2048).contains(height),
              (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let gray = CGColorSpace(name: CGColorSpace.linearGray)!
        var pixels = [UInt8](repeating: 0, count: width * height)
        context.render(CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()]), toBitmap: &pixels,
                       rowBytes: width, bounds: extent, format: .L8, colorSpace: nil)
        let x = min(width - 1, Int(point.x * Double(width)))
        let y = min(height - 1, Int(point.y * Double(height)))
        let seed = y * width + x
        guard pixels[seed] >= 128 else { return nil }

        let limit = Int(Double(pixels.count) * 0.65)
        var minX = x, maxX = x, minY = y, maxY = y, count = 0
        for row in 0..<height {
            try Task.checkCancellation()
            for column in 0..<width {
                let index = row * width + column
                let selected = pixels[index] >= 128
                pixels[index] = selected ? 255 : 0
                guard selected else { continue }
                count += 1
                minX = min(minX, column); maxX = max(maxX, column)
                minY = min(minY, row); maxY = max(maxY, row)
            }
            guard count <= limit else { return nil }
        }
        guard count >= 4 else { return nil }
        let crop = CGRect(x: minX, y: height - maxY - 1, width: maxX - minX + 1, height: maxY - minY + 1)
        let matte = CIImage(bitmapData: Data(pixels), bytesPerRow: width,
                           size: extent.size, format: .L8, colorSpace: gray)
        guard let png = context.pngRepresentation(of: matte.cropped(to: crop), format: .L8,
                                                   colorSpace: gray) else { throw PhotoError.renderFailed }
        let bounds = CGRect(x: crop.minX / extent.width, y: crop.minY / extent.height,
                            width: crop.width / extent.width, height: crop.height / extent.height)
        return Self(png: png, bounds: bounds)
    }
}
