import Foundation
import Observation

struct SavedAIPrompt: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var text: String
}

@MainActor @Observable
final class AIPromptLibrary {
    private(set) var prompts: [SavedAIPrompt]
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "ai.savedPrompts"
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        prompts = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([SavedAIPrompt].self, from: $0) } ?? []
    }
    func save(name: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 32_000 else { return }
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let title = name.isEmpty ? String(text.prefix(60)) : name
        if let index = prompts.firstIndex(where: { $0.text == text }) {
            prompts[index].name = title
        } else { prompts.insert(SavedAIPrompt(id: UUID(), name: title, text: text), at: 0) }
        persist()
    }
    func remove(_ id: UUID) { prompts.removeAll { $0.id == id }; persist() }
    private func persist() {
        if let data = try? JSONEncoder().encode(prompts) { defaults.set(data, forKey: Self.key) }
    }
}
