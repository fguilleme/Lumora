import Foundation

/// A document-owned raster revision. The immutable imported original is never overwritten.
/// A UUID (rather than a decoded path) confines references to the document's own assets.
struct AIImageReference: Codable, Sendable, Equatable {
    let id: UUID
    let parameters: AIImageParameters?

    init(id: UUID = UUID(), parameters: AIImageParameters? = nil) {
        self.id = id
        self.parameters = parameters
    }

    func url(relativeTo original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent("AIImages", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".png")
    }
}

struct AIImageParameters: Codable, Sendable, Equatable {
    let prompt: String
    let providerID: String
    let model: String?

    init(prompt: String, configuration: AIConfiguration) {
        self.prompt = prompt
        providerID = configuration.provider.rawValue
        switch configuration.provider {
        case .openAI: model = configuration.gptModel.rawValue
        case .fal: model = configuration.falModel.trimmingCharacters(in: .whitespacesAndNewlines)
        case .custom: model = configuration.customModel.isEmpty ? nil : configuration.customModel
        }
    }

    var providerTitle: String { AIProvider(rawValue: providerID)?.title ?? providerID }
}
