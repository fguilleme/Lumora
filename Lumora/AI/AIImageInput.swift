import Foundation

enum AIImageInput {
    /// ImageIO may synthesize a small EXIF block even with metadata disabled.
    /// Strip EXIF/XMP, IPTC and comments without decoding or changing the JPEG scan.
    /// Retain JFIF and ICC/color interpretation segments so the pixels look the same.
    static func withoutMetadata(_ jpeg: Data) throws -> Data {
        let bytes = [UInt8](jpeg)
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { throw AIImageError.invalidImage }
        var result = Data(bytes[0..<2])
        var offset = 2
        while offset < bytes.count {
            guard bytes[offset] == 0xff else { throw AIImageError.invalidImage }
            var markerIndex = offset + 1
            while markerIndex < bytes.count, bytes[markerIndex] == 0xff { markerIndex += 1 }
            guard markerIndex < bytes.count else { throw AIImageError.invalidImage }
            let marker = bytes[markerIndex]
            if marker == 0xda {
                result.append(contentsOf: bytes[offset...])
                return result
            }
            guard marker != 0xd9, markerIndex + 2 < bytes.count else { throw AIImageError.invalidImage }
            let length = Int(bytes[markerIndex + 1]) * 256 + Int(bytes[markerIndex + 2])
            let end = markerIndex + 1 + length
            guard length >= 2, end <= bytes.count else { throw AIImageError.invalidImage }
            if marker != 0xe1, marker != 0xed, marker != 0xfe { result.append(contentsOf: bytes[offset..<end]) }
            offset = end
        }
        throw AIImageError.invalidImage
    }
}
