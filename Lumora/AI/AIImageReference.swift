import Foundation

/// A document-owned raster revision. The immutable imported original is never overwritten.
/// A UUID (rather than a decoded path) confines references to the document's own assets.
struct AIImageReference: Codable, Sendable, Equatable {
    let id: UUID
    init(id: UUID = UUID()) { self.id = id }
    func url(relativeTo original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent("AIImages", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".png")
    }
}
